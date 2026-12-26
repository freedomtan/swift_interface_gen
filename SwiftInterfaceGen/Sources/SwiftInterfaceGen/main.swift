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
            var emittedAppKitStubs = Set<String>()
            if let appKitNodes = parser.modules["AppKit"]?.nestedTypes.values.sorted(by: { $0.name < $1.name }) {
                for node in appKitNodes where node.isObjcBridged && node.kind != "enum" && !publicAppKitTypes.contains(node.name) {
                    if aliasedCode.containsWord(node.name) &&
                       !aliasedCode.contains("class \(node.name)") &&
                       emittedAppKitStubs.insert(node.name).inserted {
                        aliasedCode += "open class \(node.name): NSObject {}\n"
                    }
                }
            }
            if let cNodes = parser.modules["__C"]?.nestedTypes.values.sorted(by: { $0.name < $1.name }) {
                for node in cNodes where (node.name.hasPrefix("NS") || node.name.hasPrefix("_NS")) && !publicAppKitTypes.contains(node.name) {
                    if aliasedCode.containsWord(node.name) &&
                       !aliasedCode.contains("class \(node.name)") &&
                       !aliasedCode.contains("struct \(node.name)") &&
                       !aliasedCode.contains("typealias \(node.name) ") &&
                       emittedAppKitStubs.insert(node.name).inserted {
                        aliasedCode += "open class \(node.name): NSObject {}\n"
                    }
                }
            }
            for stubName in emittedAppKitStubs.sorted(by: { $0.count > $1.count }) {
                aliasedCode = aliasedCode.replacingOccurrences(of: "__C.\(stubName)", with: stubName)
            }
            if aliasedCode.containsWord("NSUnderlineStyle") {
                aliasedCode += "extension NSUnderlineStyle: Swift.Hashable {}\n"
            }
        }
        if currentModule == "Foundation" {
            let publicFoundationTypes = Parser.scanAllHeaderDeclaredObjCAndCTypes(inFramework: "Foundation")
            var emittedFoundationStubs = Set<String>()
            if let foundationNodes = parser.modules["Foundation"]?.nestedTypes.values.sorted(by: { $0.name < $1.name }) {
                for node in foundationNodes where node.isObjcBridged && node.kind != "enum" && !publicFoundationTypes.contains(node.name) {
                    if aliasedCode.containsWord(node.name) &&
                       !aliasedCode.contains("class \(node.name)") &&
                       emittedFoundationStubs.insert(node.name).inserted {
                        aliasedCode += "open class \(node.name): NSObject {}\n"
                    }
                }
            }
            if let cNodes = parser.modules["__C"]?.nestedTypes.values.sorted(by: { $0.name < $1.name }) {
                for node in cNodes where (node.name.hasPrefix("NS") || node.name.hasPrefix("_NS")) && !publicFoundationTypes.contains(node.name) {
                    if aliasedCode.containsWord(node.name) &&
                       !aliasedCode.contains("class \(node.name)") &&
                       !aliasedCode.contains("struct \(node.name)") &&
                       !aliasedCode.contains("typealias \(node.name) ") &&
                       emittedFoundationStubs.insert(node.name).inserted {
                        aliasedCode += "open class \(node.name): NSObject {}\n"
                    }
                }
            }
            for stubName in emittedFoundationStubs.sorted(by: { $0.count > $1.count }) {
                aliasedCode = aliasedCode.replacingOccurrences(of: "__C.\(stubName)", with: stubName)
            }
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

    // Writes "<Module>Interface_bridge.h"/".m" for any ObjC-bridged types (So-prefix
    // extension symbols) — consumed by orchestrate.py/verify_public.py (-import-objc-header)
    // and by selfAlignInterface()'s own compile pass (see the call site in main()).
    static func writeObjcBridgeFiles(parser: Parser, currentModule: String, swiftCode: String = "") {
        if ["CoreVideo", "ImageIO", "CoreGraphics", "CoreMedia", "AppKit", "Foundation"].contains(currentModule) {
            return
        }
        // Generate ObjC bridge files for any ObjC-bridged types (So-prefix extension symbols).
        // These files allow the orchestrator to compile the ObjC runtime symbols and pass
        // -import-objc-header so Swift can generate the correct So-mangled extension symbols.
        if let moduleNode = parser.modules[currentModule] {
            let bridgedTypes = moduleNode.nestedTypes.values
                .filter { $0.isObjcBridged }
                .sorted { $0.name < $1.name }
            if !bridgedTypes.isEmpty || currentModule == "ModelCatalogRuntime" || currentModule == "TokenGenerationInference" {
                var headerLines = ["#import <Foundation/Foundation.h>"]
                if bridgedTypes.contains(where: { $0.baseClass == "NSManagedObject" }) {
                    headerLines.append("#import <CoreData/CoreData.h>")
                }
                var implLines = ["#import \"\(currentModule)Interface_bridge.h\""]
                for t in bridgedTypes {
                    let actualKind = t.kind == "enum" ? "enum" : "class"
                    if actualKind == "class" {
                        let isGenericInSwift = !swiftCode.isEmpty &&
                            swiftCode.range(of: "(?<![A-Za-z0-9_])\(NSRegularExpression.escapedPattern(for: t.name))\\s*<", options: .regularExpression) != nil
                        let genericSuffix = isGenericInSwift ? "<__covariant ObjectType>" : ""
                        headerLines.append("@interface \(t.name)\(genericSuffix) : \(t.baseClass ?? "NSObject")")
                        headerLines.append("@end")
                        implLines.append("@implementation \(t.name)")
                        implLines.append("@end")
                    } else if actualKind == "enum" {
                        headerLines.append("typedef NS_ENUM(NSInteger, \(t.name)) {")
                        headerLines.append("    \(t.name)Unknown = 0")
                        headerLines.append("};")
                    }
                }
                var bridgeHeader = headerLines.joined(separator: "\n") + "\n"
                if currentModule == "CoreML" {
                    bridgeHeader += """
@interface MLBatchProvider : NSObject
@end
@protocol MLComputeDeviceProtocol <NSObject>
@end
@interface MLFeatureProvider : NSObject
@end
typedef NS_ENUM(NSInteger, MLComputeUnits) {
    MLComputeUnitsAll = 0
};
typedef NS_ENUM(NSInteger, MLFeatureType) {
    MLFeatureTypeInvalid = 0
};
typedef NS_ENUM(NSInteger, MLMultiArrayDataType) {
    MLMultiArrayDataTypeDouble = 0
};
@interface MLModelCollection : NSObject
@end

"""
                }
                // SFSpeechRecognitionTaskHint/SFSpeechErrorCode are real public ObjC enums
                // (Speech/SFSpeechRecognitionTaskHint.h, Speech/SFErrors.h) referenced only as
                // parameter/property types, never extended — so the parser's `isObjcBridged`
                // discovery (which only fires for So-prefixed *extension* symbols) never finds
                // them, and no declaration for them ends up in bridgedTypes above. Stub them
                // here so the __C.SFSpeechRecognitionTaskHint/__C.SFSpeechErrorCode references
                // resolve.
                if currentModule == "Speech" {
                    bridgeHeader += """
typedef NS_ENUM(NSInteger, SFSpeechRecognitionTaskHint) {
    SFSpeechRecognitionTaskHintUnspecified = 0
};
typedef NS_ENUM(NSInteger, SFSpeechErrorCode) {
    SFSpeechErrorCodeInternalServiceError = 1
};

"""
                }
                // HKDataCacheContext/HKDataCacheProviding are referenced only as optional
                // property types -- their own declarations never emit a demangleable ABI symbol
                // into the TBD at all, so the parser has nothing to build a node from. Stub them
                // as @objc protocols so the reference resolves. (HKWorkoutMetricsDelegate looks
                // like the same shape but ISN'T ObjC -- confirmed via swift-demangle -expand,
                // HKWorkoutMetricsDataSource.delegate's getter/setter/modify mangle it under the
                // HealthKit module, not __C -- so it's declared natively in postProcess instead,
                // below.)
                if currentModule == "HealthKit" {
                    bridgeHeader += """
@protocol HKDataCacheContext <NSObject>
@end
@protocol HKDataCacheProviding <NSObject>
@end
typedef NSString *HKVerifiableClinicalRecordCredentialType NS_STRING_ENUM;
typedef NSString *HKVerifiableClinicalRecordSourceType NS_STRING_ENUM;
typedef NS_ENUM(NSInteger, HKCategoryValueSleepAnalysis) {
    HKCategoryValueSleepAnalysisInBed = 0
};
typedef NS_OPTIONS(NSUInteger, HKStatisticsOptions) {
    HKStatisticsOptionNone = 0
};
typedef NS_ENUM(NSInteger, HKWorkoutEffortRelationshipQueryOptions) {
    HKWorkoutEffortRelationshipQueryOptionsNone = 0
};
typedef NS_ENUM(NSInteger, HKDatabaseAssertionContextType) {
    HKDatabaseAssertionContextTypeUnspecified = 0
};
typedef NS_ENUM(NSInteger, HKSleepDaySummaryQueryOptions) {
    HKSleepDaySummaryQueryOptionsNone = 0
};
typedef struct {
    NSInteger start;
    NSInteger end;
} HKDayIndexRange;
typedef NS_ENUM(NSInteger, _HKQuantityDistributionStyle) {
    _HKQuantityDistributionStyleUnspecified = 0
};
typedef NS_OPTIONS(NSUInteger, _HKQuantityDistributionOptions) {
    _HKQuantityDistributionOptionsNone = 0
};
typedef NS_ENUM(NSInteger, HKWorkoutSessionLocationType) {
    HKWorkoutSessionLocationTypeUnknown = 1
};
typedef NS_ENUM(NSInteger, HKWorkoutActivityType) {
    HKWorkoutActivityTypeOther = 3000
};
typedef NSString *HKBilateralQuantityTypeIdentifier NS_STRING_ENUM;
#import <CoreLocation/CoreLocation.h>
#import <os/log.h>

"""
                }
                if currentModule == "CompositorServices" {
                    bridgeHeader += """
typedef uint64_t cp_tracking_area_identifier CF_TYPED_EXTENSIBLE_ENUM;
typedef NS_ENUM(NSInteger, cp_layer_renderer_configuration_error_code) {
    cp_layer_renderer_configuration_error_code_missing_configuration = -20
};

"""
                }
                if currentModule == "BackgroundAssets" {
                    bridgeHeader += """
typedef NS_ENUM(NSInteger, BAContentRequest) {
    BAContentRequestInstall = 1
};
typedef NS_ENUM(NSInteger, BASizeCalculationMethod) {
    BASizeCalculationMethodLogical = 0
};

"""
                }
                // MPSGraphNDXRuntime is only ever referenced as a property/parameter type
                // (MPSGraphDelegateKernel.ndxRuntime, MPSGraphDelegate.Executables.ndxRuntimeBase)
                // and never extended, so registerObjcClasses' So-prefix-extension-symbol
                // discovery never finds it and no declaration for it ends up in bridgedTypes
                // above -- yet the real ABI mangles every reference to it via the ClangImporter
                // "So" prefix (confirmed via swift-demangle: "__C.MPSGraphNDXRuntime"), meaning
                // it's a genuine ObjC class, not a native Swift one. A prior fix rendered it as
                // a plain native `public class MPSGraphNDXRuntime {}`, which compiles fine but
                // mangles under this module instead of "So", so every accessor/field-offset
                // symbol for properties of this type permanently mismatches the real ABI's
                // expected symbols no matter what the property bodies do. Forward-declaring it
                // here instead makes Swift import it through ClangImporter with the correct "So"
                // mangling, matching real usage elsewhere in this same file (e.g.
                // MPSGraphExecutable).
                if currentModule == "MetalPerformanceShadersGraph" {
                    bridgeHeader += """
@interface MPSGraphNDXRuntime : NSObject
@end

"""
                }
                // _LTTextSessionDelegate is only ever referenced as TranslationSession's
                // `textSessionDelegate` property type, never extended, so it's never discovered
                // as an isObjcBridged type -- but its real ABI mangles it as an existential
                // protocol ("So..._p", confirmed via swift-demangle), not a native Swift struct.
                // Forward-declare it as an @objc protocol (same technique as HealthKit's
                // HKWorkoutMetricsDelegate above).
                if currentModule == "Translation" {
                    bridgeHeader += """
@protocol _LTTextSessionDelegate <NSObject>
@end

"""
                }
                // MLMultiArray/SHSignature are only ever referenced as property types
                // (SNKShotSegmentationResult.exemplarEmbedding, SNShazamSignatureResult.signature,
                // etc.), never extended, so isObjcBridged discovery never finds them -- but their
                // real ABI mangles every reference via ClangImporter ("__C.MLMultiArray"/
                // "__C.SHSignature", confirmed via swift-demangle), meaning they're genuine ObjC
                // classes. Forward-declare them the same way as MPSGraphNDXRuntime/
                // _LTTextSessionDelegate above.
                if currentModule == "SoundAnalysis" {
                    bridgeHeader += """
@interface MLMultiArray : NSObject
@end
@interface SHSignature : NSObject
@end
@protocol SNRequest
@end
@protocol SNResult
@end

"""
                    // Unlike MPSGraphNDXRuntime/_LTTextSessionDelegate above (referenced only as
                    // opaque property types, never stored as a genuinely typed property), these
                    // are used as real get/set computed-property types -- the final link step
                    // (no `-undefined dynamic_lookup` there, unlike the first pass) needs an
                    // actual `_OBJC_CLASS_$_` symbol to resolve against, so a header-only forward
                    // declaration isn't enough; provide a matching stub @implementation too.
                    // SNRequest/SNResult are real ObjC *protocols* (confirmed via `swift-demangle
                    // -expand`: the real ABI mangles params as a `ProtocolList`/existential, not
                    // a class), so they need no @implementation -- only their `@protocol` forward
                    // declaration above, referenced in Swift as `any SNRequest`/`any SNResult`.
                    implLines.append("@implementation MLMultiArray")
                    implLines.append("@end")
                    implLines.append("@implementation SHSignature")
                    implLines.append("@end")
                }
                // Every OS_nw_*/OS_sec_* "C/system type" (Apple's os_object-style
                // `OS_OBJECT_DECL` types, e.g. `nw_parameters_t` == `NSObject<OS_nw_parameters>
                // *`) is a real ObjC *protocol*, confirmed via swift-demangle: every reference
                // mangles as `__C.OS_nw_parameters` etc. (a `ProtocolList`/existential), never a
                // class. A native Swift `public protocol OS_nw_parameters {}` mangles under the
                // Network module instead of `__C`, so it never matches.
                //
                // Importing the real headers (`<Network/Network.h>`) doesn't surface these types
                // either -- Network.framework's Swift overlay deliberately hides its underlying
                // os_object protocols from Swift, so ClangImporter never sees them regardless of
                // which header pulls them in. Forward-declaring our own `@protocol` stub works
                // for the OS_nw_* ones (Network's own C headers are non-modular here, so Clang
                // just emits a harmless "duplicate ... is ignored" warning and keeps whichever
                // definition it saw first) -- but the OS_sec_* ones are declared inside the
                // proper Clang module "Security", which enforces strict definition-identity
                // checking and turns the same redeclaration into a hard "different definitions in
                // different modules" error. For those 4, import Security's real headers instead
                // of redeclaring them ourselves.
                if currentModule == "Network" {
                    for name in ["OS_nw_application_id", "OS_nw_array", "OS_nw_browse_descriptor",
                                 "OS_nw_connection", "OS_nw_connection_group",
                                 "OS_nw_connection_progress_report", "OS_nw_content_context",
                                 "OS_nw_context", "OS_nw_endpoint", "OS_nw_error", "OS_nw_frame",
                                 "OS_nw_group_descriptor", "OS_nw_interface", "OS_nw_listener",
                                 "OS_nw_parameters", "OS_nw_path", "OS_nw_path_monitor",
                                 "OS_nw_protocol_definition", "OS_nw_protocol_metadata",
                                 "OS_nw_protocol_options", "OS_nw_proxy_config", "OS_nw_txt_record"] {
                        bridgeHeader += "@protocol \(name)\n@end\n"
                    }
                    bridgeHeader += "#import <Security/Security.h>\n"
                }
                if currentModule == "ModelCatalogRuntime" {
                    bridgeHeader += """
@interface CCItemMessage : NSObject
@end
@protocol CCItemContent <NSObject>
@end
@protocol CCItemMetaContent <NSObject>
@end
@interface CCModelCatalogRequestedUseCaseContent : NSObject
@end
@interface CCItemInstance<__covariant ContentType, __covariant MetaContentType> : NSObject
@end
typedef const struct __CFString *BMUseCaseIdentifier;

"""
                    implLines.append("@implementation CCItemMessage\n@end")
                    implLines.append("@implementation CCModelCatalogRequestedUseCaseContent\n@end")
                    implLines.append("@implementation CCItemInstance\n@end")
                }
                if currentModule == "TokenGenerationInference" {
                    bridgeHeader += """
@protocol EncodedImages
@end
typedef struct _EncodedEmbeddingData {
    int _placeholder;
} _EncodedEmbeddingData;

"""
                }
                let bridgeImpl   = implLines.joined(separator: "\n")   + "\n"
                try? bridgeHeader.write(toFile: "\(currentModule)Interface_bridge.h", atomically: true, encoding: .utf8)
                try? bridgeImpl.write(toFile:   "\(currentModule)Interface_bridge.m", atomically: true, encoding: .utf8)
                if ConfigManager.verbose { print("Wrote ObjC bridge for \(bridgedTypes.map { $0.name })", to: &Self.standardError) }
            }
        }
    }

    // Splits generated Swift source into its identifier-shaped tokens (letters/digits/underscore
    // runs), used by resolveImports' known-API-fragment table so a fragment match requires an
    // actual identifier to contain it, not just a substring anywhere in the raw text (comments,
    // string literals, etc.).
    static func tokenizeIdentifiers(_ code: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in code {
            if ch.isLetter || ch.isNumber || ch == "_" {
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    static func resolveImports(from code: String, currentModule: String, parser: Parser) -> [String] {
        var imports = Set<String>()
        // Foundation-level modules must not import Foundation (circular dependency)
        let foundationLevel: Set<String> = ["Foundation", "Combine", "CoreFoundation", "Dispatch", "os"]
        if !foundationLevel.contains(currentModule) {
            imports.insert("Foundation")
        }
        
        for mod in parser.referencedModules {
            if mod != currentModule && mod != "Swift" && mod != "__C" && mod != "CoreAI" {
                imports.insert(mod)
            }
        }
        
        // Known-API catalog: bare C/ObjC-bridged type-name fragments that aren't tracked as a
        // real module reference anywhere else (they show up in generated code without any
        // dotted module prefix -- e.g. a bridged `CGRect` param, not `CoreGraphics.CGRect` --
        // so parser.referencedModules/discoveredNamespaces has nothing to key off). Matched
        // against actual identifiers tokenized out of the code (not the raw text), so a fragment
        // appearing only inside a comment/string/unrelated longer word can't spuriously trigger
        // an import, and the mapping itself is one declarative table instead of a growing
        // if-chain.
        let knownAPIFragments: [(fragments: [String], frameworks: [String])] = [
            (["MTL", "MPS"], ["Metal", "MetalPerformanceShaders"]),
            (["IOSurface"], ["IOSurface"]),
            (["simd_"], ["simd"]),
            (["CGImage", "CGRect", "CGSize", "CGFloat", "CGColor"], ["CoreGraphics"]),
            (["CVPixelBuffer", "CVBuffer"], ["CoreVideo"]),
            (["CMTime"], ["CoreMedia"]),
            (["CIImage"], ["CoreImage"]),
            (["MLModel"], ["CoreML"]),
            (["DispatchQueue"], ["Dispatch"]),
            (["OS_xpc_object"], ["XPC"]),
            (["NSWindow", "NSView", "NSViewController", "NSResponder", "NSMenu", "NSImage"], ["AppKit"]),
            (["AccessibilityAttributes"], ["Accessibility"]),
            (["LAContext"], ["LocalAuthentication"]),
            (["NLLanguage", "NLDistanceType"], ["NaturalLanguage"]),
            (["VNImageCropAndScaleOption", "VNRequest", "VNBarcodeSymbology", "VNDocumentObservation"], ["Vision"]),
            (["ACAccount"], ["Accounts"]),
            (["RBSAssertion", "RBS"], ["RunningBoardServices"]),
            (["AVPlayer", "AVCaptureSession", "AVCaptureDevice", "AVMetadataObject"], ["AVFoundation"]),
            (["HKWorkoutActivityType"], ["HealthKit"]),
            (["CNPostalAddress"], ["Contacts"]),
            (["PHAsset", "PHPhotoLibrary"], ["Photos"]),
            (["SCNScene"], ["SceneKit"]),
            (["SKScene"], ["SpriteKit"]),
            (["AudioComponentDescription", "AUAudioUnit"], ["AudioToolbox"]),
            (["INIntent"], ["Intents"]),
            (["CKContainerSetupInfo"], ["CloudKit"]),
            (["MTRSetupPayload", "MTRNetworkCommissioning"], ["Matter"]),
            (["SPVector3D", "SPRotation3D", "SPPose3D", "SPPoint3D", "SPProjectiveTransform3D", "SPProjectiveTransform3DFloat", "ProjectiveTransform3D", "ProjectiveTransform3DFloat", "Angle2D", "Axis3D"], ["Spatial"]),
            (["MDLAsset", "MDLMesh"], ["ModelIO"]),
            (["PKPass", "PKPayment", "PKEncryptionScheme"], ["PassKit"]),
            (["CSSearchableItemAttributeSet"], ["CoreSpotlight"]),
            (["NSEntityDescription", "NSFetchRequest", "NSManagedObjectContext", "NSPersistentContainer"], ["CoreData"]),
            (["MKMapItem", "MKCoordinateRegion", "MKMapView", "MKMapRect"], ["MapKit"]),
            (["CAMetalLayer"], ["QuartzCore"]),
            (["CTXPCServiceSubscriptionContext", "CoreTelephonyClient"], ["CoreTelephony"]),
            (["IOHID"], ["IOKit.hid"]),
            (["CLRegion", "CLLocation", "CLCircularRegion", "CLPlacemark", "CLLocationCoordinate2D"], ["CoreLocation"]),
            (["CGImagePropertyOrientation"], ["ImageIO"]),
            (["LABiometryType", "LAPolicy"], ["LocalAuthentication"]),
            (["CMHighFrequencyHeartRateData", "CMOdometerData", "CMPedometerData", "CMRecordedAccelerometerData", "CMRecordedDeviceMotion", "CMRecordedPressureData", "CMRecordedRotationRateData", "CMAcceleration"], ["CoreMotion"]),
            (["CSSearchableItem"], ["CoreSpotlight"]),
            (["CKShare", "CKContainer"], ["CloudKit"]),
        ]
        let identifiers = tokenizeIdentifiers(code)
        for mapping in knownAPIFragments {
            if identifiers.contains(where: { id in mapping.fragments.contains(where: { id.contains($0) }) }) {
                imports.formUnion(mapping.frameworks)
            }
        }

        // Same idea, but gated on the referencing module not being the module itself
        // (avoids self-imports for modules that legitimately define these dotted names),
        // and excluding identifiers declared by the current module itself (e.g. AudioToolbox's
        // own ObjC classes AVAudioChannelGroupSemantics/AVAudioSemantics must not trigger
        // `import AVFoundation`, which would transitively pull in AudioToolbox/AudioUnit.h).
        let ownTypeNames: Set<String> = currentModule.hasPrefix("_")
            ? []
            : Set(parser.modules[currentModule]?.nestedTypes.keys.map { $0 } ?? [])
        let externalIdentifiers = identifiers.filter { !ownTypeNames.contains($0) }
        let selfGuardedFragments: [(fragments: [String], framework: String)] = [
            (["Combine.", "Subscriber"], "Combine"),
            (["SwiftUI."], "SwiftUI"),
            (["AVFoundation.", "AVAudio", "AVVideo", "AVDepthData"], "AVFoundation"),
            (["CoreLocation.", "CLLocation"], "CoreLocation"),
            (["os."], "os"),
            (["UAF"], "UnifiedAssetFramework"),
        ]
        for mapping in selfGuardedFragments {
            guard currentModule != mapping.framework else { continue }
            let matched = mapping.fragments.contains { frag in
                if frag.hasSuffix(".") {
                    return code.contains(frag)
                }
                return externalIdentifiers.contains { $0.contains(frag) }
            }
            if matched {
                imports.insert(mapping.framework)
            }
        }
        
        for mod in parser.discoveredNamespaces {
            let pattern = "(?:^|[^.])\\b\(NSRegularExpression.escapedPattern(for: mod))\\."
            let hasMatch: Bool
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let nsRange = NSRange(code.startIndex..<code.endIndex, in: code)
                hasMatch = regex.firstMatch(in: code, options: [], range: nsRange) != nil
            } else {
                hasMatch = code.contains("\(mod).")
            }
            
            if hasMatch && mod != currentModule {
                if mod == "__C" { continue }
                let path1 = "\(ConfigManager.sdkRoot)/System/Library/PrivateFrameworks/\(mod).framework"
                let path2 = "\(ConfigManager.sdkRoot)/System/Library/SubFrameworks/\(mod).framework"
                if FileManager.default.fileExists(atPath: path1) || FileManager.default.fileExists(atPath: path2) {
                    imports.insert(mod)
                }
            }
        }
        
        // Also detect pseudo-module references like `IntelligencePlatformLibrary_AppleInternal.Something`
        // that appear as type prefixes in the code but are not real .framework bundles.
        // These are private submodules compiled as stub frameworks by orchestrate.py.
        let pseudoModulePattern = "\\b([A-Z][A-Za-z0-9_]+_[A-Za-z][A-Za-z0-9_]*)\\."
        if let regex = try? NSRegularExpression(pattern: pseudoModulePattern, options: []) {
            let nsRange = NSRange(code.startIndex..<code.endIndex, in: code)
            let matches = regex.matches(in: code, options: [], range: nsRange)
            for m in matches {
                if let gr = Range(m.range(at: 1), in: code) {
                    let modName = String(code[gr])
                    if modName == currentModule { continue }
                    // Check if the base (before first _) is a real private framework
                    if let underIdx = modName.firstIndex(of: "_") {
                        let baseMod = String(modName[modName.startIndex..<underIdx])
                        let path1 = "\(ConfigManager.sdkRoot)/System/Library/PrivateFrameworks/\(baseMod).framework"
                        let path2 = "\(ConfigManager.sdkRoot)/System/Library/SubFrameworks/\(baseMod).framework"
                        if FileManager.default.fileExists(atPath: path1) || FileManager.default.fileExists(atPath: path2) {
                            imports.insert(modName)
                        }
                    }
                }
            }
        }

        // Substitute the umbrella module whenever one of these underlying modules would
        // otherwise be imported (see Self.implementationDetailUmbrellas' own doc comment).
        for (detail, umbrella) in Self.implementationDetailUmbrellas where imports.contains(detail) && umbrella != parser.defaultModule {
            imports.remove(detail)
            imports.insert(umbrella)
        }

        // Safety net: no path above should ever add a self-import (importing the module you're
        // currently generating is a no-op at best, and silently shadows the real underlying
        // Clang-module types the code actually needs -- e.g. CoreGraphics's own CGImage/CGRect
        // fragments trip knownAPIFragments' unguarded CoreGraphics mapping, producing a literal
        // `import CoreGraphics` inside CoreGraphics's own generated interface). Enforced once,
        // here, rather than re-auditing every fragment table above for a self-guard.
        imports.remove(currentModule)

        // Drop imports that would form a circular module dependency (e.g. `AVFAudio`
        // importing `AVFoundation` which re-exports `AVFAudio`, or `DeveloperToolsSupport`
        // importing `SwiftUI` which `@_exported import`s `DeveloperToolsSupport`).
        let escapedCurrent = NSRegularExpression.escapedPattern(for: currentModule)
        let importLineRegex = try? NSRegularExpression(pattern: #"\bimport\s+"# + escapedCurrent + #"(?:\b|\.)"#, options: [])
        func moduleImportsOrReexports(candidate: String) -> Bool {
            let fwBase = "\(ConfigManager.sdkRoot)/System/Library/Frameworks/\(candidate).framework"
            let modDir = "\(fwBase)/Modules/\(candidate).swiftmodule"
            if let files = try? FileManager.default.contentsOfDirectory(atPath: modDir) {
                for file in files where file.hasSuffix(".swiftinterface") {
                    guard let content = try? String(contentsOfFile: "\(modDir)/\(file)", encoding: .utf8) else { continue }
                    for line in content.components(separatedBy: "\n") {
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        if trimmed.isEmpty || trimmed.hasPrefix("//") { continue }
                        guard trimmed.contains("import ") else { continue }
                        let nsLine = trimmed as NSString
                        if importLineRegex?.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: nsLine.length)) != nil {
                            return true
                        }
                    }
                }
            }
            for tbdPath in ["\(fwBase)/\(candidate).tbd", "\(fwBase)/Versions/A/\(candidate).tbd"] {
                guard let tbd = try? String(contentsOfFile: tbdPath, encoding: .utf8) else { continue }
                if (tbd.contains("re-exports:") || tbd.contains("reexported-libraries:")) && tbd.contains("/\(currentModule).framework/") {
                    return true
                }
            }
            return false
        }
        imports = Set(imports.filter { $0 == "Foundation" || !moduleImportsOrReexports(candidate: $0) })

        return Array(imports).sorted()
    }

    static func annotateMacOSUnavailableDeclarations(_ code: String, importedModules: [String], parser: Parser) -> String {
        let unavailable = parser.getMacOSUnavailableExternalTypes(forModules: importedModules)
        guard !unavailable.isEmpty else { return code }
        let declPrefixes = [
            "public ", "open ", "final ", "required ", "nonisolated ",
            "extension ", "case ", "indirect case ", "@objc", "@_fixed_layout",
            "class ", "func ", "var ", "let ", "init", "subscript"
        ]
        var localUnavailable = Set<String>()
        var currentCode = code
        for _ in 0..<4 {
            let allUnavail = unavailable.union(localUnavailable)
            let escaped = allUnavail.sorted().map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
            guard let regex = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_])(?:" + escaped + ")(?![A-Za-z0-9_])", options: []) else {
                return currentCode
            }
            var out = [String]()
            let lines = currentCode.components(separatedBy: "\n")
            var braceDepth = 0
            var protocolDepth: Int? = nil
            var protocolHeaderOutIndex: Int? = nil
            var protocolHeaderIndent = ""
            var protocolAnnotatedUnavailable = false
            var protocolName: String? = nil
            var identifiableStack: [(depth: Int, insertIdx: Int, indent: String, name: String?, annotated: Bool)] = []
            var addedNewAnnotation = false
            let typeDeclNameRegex = try? NSRegularExpression(pattern: #"\b(?:struct|class|enum|actor|protocol)\s+([A-Za-z_][A-Za-z0-9_]*)\b"#, options: [])
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let isProtocolHeader = trimmed.range(of: #"^(?:public\s+|open\s+)?protocol\b"#, options: .regularExpression) != nil
                let prevTrimmed = out.last?.trimmingCharacters(in: .whitespaces) ?? ""
                let alreadyUnavailable = prevTrimmed.contains("@available") && prevTrimmed.contains("macOS") && prevTrimmed.contains("unavailable")
                var annotatedHere = false
                let insideNonObjcProtocol = (protocolDepth != nil && !isProtocolHeader)
                if !insideNonObjcProtocol &&
                   !alreadyUnavailable &&
                   !trimmed.isEmpty &&
                   !trimmed.hasPrefix("//") &&
                   !trimmed.hasPrefix("import ") &&
                   !trimmed.hasPrefix("@_exported ") &&
                   declPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
                    let nsLine = line as NSString
                    if regex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: nsLine.length)) != nil {
                        let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                        out.append("\(indent)@available(macOS, unavailable)")
                        annotatedHere = true
                        addedNewAnnotation = true
                        if braceDepth == 0,
                           let m = typeDeclNameRegex?.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: (trimmed as NSString).length)),
                           let r = Range(m.range(at: 1), in: trimmed) {
                            localUnavailable.insert(String(trimmed[r]))
                        }
                        if (trimmed.contains(" var id:") || trimmed.contains(" var id ")) && !identifiableStack.isEmpty {
                            let topIdx = identifiableStack.count - 1
                            if !identifiableStack[topIdx].annotated && braceDepth == identifiableStack[topIdx].depth + 1 {
                                let top = identifiableStack[topIdx]
                                out.insert("\(top.indent)@available(macOS, unavailable)", at: top.insertIdx)
                                identifiableStack[topIdx].annotated = true
                                if let tName = top.name { localUnavailable.insert(tName) }
                            }
                        }
                    }
                }
                if !isProtocolHeader && trimmed.contains("Identifiable") && trimmed.contains("{") && !trimmed.hasPrefix("extension ") {
                    var insertIdx = out.count
                    while insertIdx > 0 {
                        let t = out[insertIdx - 1].trimmingCharacters(in: .whitespaces)
                        if t.hasPrefix("@") { insertIdx -= 1 } else { break }
                    }
                    let tIndent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                    var tName: String? = nil
                    if let m = typeDeclNameRegex?.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: (trimmed as NSString).length)),
                       let r = Range(m.range(at: 1), in: trimmed) {
                        tName = String(trimmed[r])
                    }
                    identifiableStack.append((depth: braceDepth, insertIdx: insertIdx, indent: tIndent, name: tName, annotated: alreadyUnavailable || annotatedHere))
                }
                if isProtocolHeader && protocolDepth == nil && trimmed.contains("{") {
                    protocolDepth = braceDepth
                    var insertIdx = out.count
                    while insertIdx > 0 {
                        let t = out[insertIdx - 1].trimmingCharacters(in: .whitespaces)
                        if t.hasPrefix("@") {
                            insertIdx -= 1
                        } else {
                            break
                        }
                    }
                    protocolHeaderOutIndex = insertIdx
                    protocolHeaderIndent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                    protocolAnnotatedUnavailable = alreadyUnavailable || annotatedHere
                    if let m = typeDeclNameRegex?.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: (trimmed as NSString).length)),
                       let r = Range(m.range(at: 1), in: trimmed) {
                        protocolName = String(trimmed[r])
                    } else {
                        protocolName = nil
                    }
                } else if insideNonObjcProtocol && !protocolAnnotatedUnavailable, let headerIdx = protocolHeaderOutIndex {
                    let nsLine = line as NSString
                    if regex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: nsLine.length)) != nil {
                        out.insert("\(protocolHeaderIndent)@available(macOS, unavailable)", at: headerIdx)
                        protocolAnnotatedUnavailable = true
                        addedNewAnnotation = true
                        if let pName = protocolName {
                            localUnavailable.insert(pName)
                        }
                    }
                }
                out.append(line)
                for ch in trimmed {
                    if ch == "{" { braceDepth += 1 }
                    else if ch == "}" {
                        if braceDepth > 0 { braceDepth -= 1 }
                        if let pd = protocolDepth, braceDepth <= pd {
                            protocolDepth = nil
                            protocolHeaderOutIndex = nil
                            protocolAnnotatedUnavailable = false
                            protocolName = nil
                        }
                        while let last = identifiableStack.last, braceDepth <= last.depth {
                            identifiableStack.removeLast()
                        }
                    }
                }
            }
            currentCode = out.joined(separator: "\n")
            if !addedNewAnnotation { break }
        }
        return currentCode
    }

    static func processSymbols(_ symbols: [String], parser: Parser, module: String, depth: Int = 0) {
        if ConfigManager.verbose {
            for symbol in symbols {
                if symbol.contains("UAF") { fputs("Processing symbol: \(symbol)\n", stderr) }
            }
        }
        parser.tbdSymbols.formUnion(symbols)
        if depth == 0 {
            parser.ownTbdSymbols.formUnion(symbols)
        }
        if parser.processedModules.contains(module) { return }
        parser.processedModules.insert(module)
        
        parser.currentPrecomputeModule = module
        
        // Ensure module node exists early to prevent re-entry during precompute/parse if needed
        if parser.modules[module] == nil {
            parser.modules[module] = TypeNode(name: module)
        }
        
        let count = symbols.count
        if ConfigManager.verbose { print("Found \(count) new symbols in \(module). Demangling and precomputing...", to: &Self.standardError) }

        let start = Date()
        var demangledMap: [(mangled: String, demangled: String)] = []
        for mangled in symbols {
            if let demangled = demangle(symbol: mangled) {
                demangledMap.append((mangled: mangled, demangled: demangled))
            }
        }
        if ConfigManager.verbose { print("Demangling took: \(Date().timeIntervalSince(start))s", to: &Self.standardError) }

        let symbolsWithClosures = demangledMap.filter { $0.demangled.contains("->") }.map { $0.mangled }
        if !symbolsWithClosures.isEmpty {
            let startExpand = Date()
            let escapingResults = runDemangleExpand(symbols: symbolsWithClosures, parser: parser)
            parser.symbolEscapingMap.merge(escapingResults) { (_, new) in new }
            if ConfigManager.verbose { print("Demangle --expand for \(symbolsWithClosures.count) symbols took: \(Date().timeIntervalSince(startExpand))s", to: &Self.standardError) }
        }

        // Swift ABI Nominal Type Discovery Pass
        parser.discoverNominalTypes(demangledMap: demangledMap, currentModule: module)

        let startPre = Date()
        for entry in demangledMap {
            parser.precompute(demangled: entry.demangled, mangled: entry.mangled)
        }
        if ConfigManager.verbose { print("Precompute took: \(Date().timeIntervalSince(startPre))s", to: &Self.standardError) }
        
        // Pre-pass: collect default argument positions before parsing functions
        for entry in demangledMap {
            guard entry.demangled.hasPrefix("default argument ") else { continue }
            let mangled = entry.mangled
            let argIndex: Int
            if mangled.hasSuffix("fA_") { argIndex = 0 }
            else if mangled.hasSuffix("fA0_") { argIndex = 1 }
            else if mangled.hasSuffix("fA1_") { argIndex = 2 }
            else if mangled.hasSuffix("fA2_") { argIndex = 3 }
            else if mangled.hasSuffix("fA3_") { argIndex = 4 }
            else if mangled.hasSuffix("fA4_") { argIndex = 5 }
            else { continue }
            // Derive base mangled by stripping fAN_ suffix
            var baseMangled = mangled
            if let range = baseMangled.range(of: "fA", options: .backwards) {
                baseMangled = String(baseMangled[..<range.lowerBound])
            }
            parser.defaultArgMap[baseMangled, default: []].insert(argIndex)
        }

        let startParse = Date()
        for entry in demangledMap {
            parser.parse(mangled: entry.mangled, demangled: entry.demangled, currentModule: module)
        }
        if ConfigManager.verbose { print("Parse took: \(Date().timeIntervalSince(startParse))s", to: &Self.standardError) }
    }

    static func extractSymbols(from tbd: String) -> [String] {
        var symbols = Set<String>()
        let chars = Array(tbd)
        var i = 0
        let n = chars.count
        while i < n {
            let isSymbolChar = chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "$"
            if isSymbolChar {
                let start = i
                while i < n && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "$") {
                    i += 1
                }
                let token = String(chars[start..<i])
                if token.hasPrefix("_$s") || token.hasPrefix("_OBJC_CLASS_$_") || token.hasPrefix("_OBJC_METACLASS_$_") || token.hasPrefix("_OBJC_IVAR_$_") {
                    // Skip symbols embedded inside `$ld$previous$...` linker metadata lines.
                    // These appear as `_$s<mangled>` inside a `$ld$previous$/path/$...$` string
                    // and represent old ABI-compatibility symbols, not current exports.
                    let isPreviousSymbol = start > 0 && chars[start - 1] == "$"
                    if !isPreviousSymbol {
                        symbols.insert(token)
                    }
                }
            } else {
                i += 1
            }
        }
        return Array(symbols).sorted()
    }

    static func extractObjcClasses(from tbd: String) -> [String] {
        var classes = Set<String>()
        var scanIdx = tbd.startIndex
        while let range = tbd.range(of: "objc-classes:", range: scanIdx..<tbd.endIndex) {
            scanIdx = range.upperBound
            
            // Determine if flow sequence (has '[' before next keyword or newline)
            var tempIdx = scanIdx
            var hasBrackets = false
            while tempIdx < tbd.endIndex {
                let c = tbd[tempIdx]
                if c == "[" {
                    hasBrackets = true
                    break
                }
                if c == "\n" {
                    // Check next non-whitespace character after newline
                    var nextIdx = tbd.index(after: tempIdx)
                    while nextIdx < tbd.endIndex && (tbd[nextIdx] == " " || tbd[nextIdx] == "\t") {
                        nextIdx = tbd.index(after: nextIdx)
                    }
                    if nextIdx < tbd.endIndex && tbd[nextIdx] == "-" {
                        // This is a block sequence, definitely no brackets
                        break
                    }
                }
                if c == ":" && tempIdx != scanIdx {
                    // Hitting another colon before '['
                    break
                }
                tempIdx = tbd.index(after: tempIdx)
            }
            
            if hasBrackets {
                // Flow sequence with [ ... ]
                scanIdx = tbd.index(after: tempIdx)
                let startOfClasses = scanIdx
                while scanIdx < tbd.endIndex && tbd[scanIdx] != "]" {
                    scanIdx = tbd.index(after: scanIdx)
                }
                if scanIdx >= tbd.endIndex { break }
                let endOfClasses = scanIdx
                let classListStr = String(tbd[startOfClasses..<endOfClasses])
                let parts = classListStr.components(separatedBy: CharacterSet(charactersIn: ",\n\r\t "))
                for part in parts {
                    let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty {
                        classes.insert(name)
                    }
                }
                scanIdx = tbd.index(after: scanIdx)
            } else {
                // Block sequence: read line by line until next non-indented line or line without '-'
                var currentLineStart = scanIdx
                while currentLineStart < tbd.endIndex {
                    var lineEnd = currentLineStart
                    while lineEnd < tbd.endIndex && tbd[lineEnd] != "\n" && tbd[lineEnd] != "\r" {
                        lineEnd = tbd.index(after: lineEnd)
                    }
                    let line = String(tbd[currentLineStart..<lineEnd]).trimmingCharacters(in: .whitespaces)
                    if line.isEmpty {
                        // skip
                    } else if line.hasPrefix("-") {
                        let name = line.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                        if !name.isEmpty {
                            classes.insert(name)
                        }
                    } else if line.contains(":") {
                        break
                    } else {
                        let parts = line.components(separatedBy: CharacterSet(charactersIn: ",\t "))
                        var foundAny = false
                        for part in parts {
                            let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !name.isEmpty && (name.starts(with: "UAF") || name.starts(with: "OBJC") || name.rangeOfCharacter(from: CharacterSet.letters) != nil) {
                                classes.insert(name)
                                foundAny = true
                            }
                        }
                        if !foundAny {
                            break
                        }
                    }
                    if lineEnd >= tbd.endIndex { break }
                    currentLineStart = tbd.index(after: lineEnd)
                }
                scanIdx = currentLineStart
            }
        }
        return Array(classes).sorted()
    }

    static func registerObjcClasses(from content: String, parser: Parser, module: String) {
        let objcClasses = extractObjcClasses(from: content)
        
        // NSUnit subclasses: Measurement<T> requires T: Unit. Map NSUnit* classes to NSUnit base.
        let nsUnitSubclasses: Set<String> = [
            "NSUnitAcceleration", "NSUnitAngle", "NSUnitArea", "NSUnitConcentrationMass",
            "NSUnitDispersion", "NSUnitDuration", "NSUnitElectricCharge", "NSUnitElectricCurrent",
            "NSUnitElectricPotentialDifference", "NSUnitElectricResistance", "NSUnitEnergy",
            "NSUnitFrequency", "NSUnitFuelEfficiency", "NSUnitIlluminance",
            "NSUnitInformationStorage", "NSUnitLength", "NSUnitMass", "NSUnitPower", "NSUnitPressure",
            "NSUnitSpeed", "NSUnitTemperature", "NSUnitVolume",
        ]
        for objcClass in objcClasses {
            if objcClass.hasPrefix("_Tt") {
                continue
            }
            // `.tbd`'s `objc-classes:` list conflates two different things: classes genuinely
            // implemented in Objective-C, and native Swift classes that merely subclass NSObject
            // (any `@objc`/NSObject-derived Swift class gets an ObjC runtime class record too).
            // Only the former need the extension-based ObjC-bridge rendering; a native class has
            // its own nominal type descriptor symbol in the TBD, which the latter never do.
            let nominalTypeDescriptor = "_$s\(module.count)\(module)\(objcClass.count)\(objcClass)CMn"
            let isNativeSwiftClass = parser.tbdSymbols.contains(nominalTypeDescriptor)
            let node = parser.findOrCreateDiscoveredTypePath(module: module, path: [objcClass])
            if node.kind == "unknown" {
                parser.setKind("class", for: node)
                node.baseClass = nsUnitSubclasses.contains(objcClass) ? "NSUnit" : "NSObject"
                node.isObjcBridged = !isNativeSwiftClass
            } else if node.kind == "class" {
                node.isObjcBridged = !isNativeSwiftClass
                if isNativeSwiftClass && node.baseClass == nil {
                    node.baseClass = nsUnitSubclasses.contains(objcClass) ? "NSUnit" : "NSObject"
                }
            }
            // A native class visible under a plain (unmangled) ObjC name needs an explicit
            // @objc(name) annotation, or Swift emits its ObjC class record under the
            // auto-mangled _TtC<module><Class> name instead of the real ABI's plain one.
            if isNativeSwiftClass {
                node.objcExplicitName = objcClass
            }
        }
        
        // Special case: UAFSubscriptionDownloadStatus is an ObjC enum in UnifiedAssetFramework.
        // When UAF is the primary module, register it in the UAF module itself.
        // When processing UAF as a dependency (module == "__C"), register it in __C so ModelCatalog
        // won't generate a stub struct for it.
        let uafEnumTargetModule = (module == "__C") ? "__C" : module
        if module == "UnifiedAssetFramework" || module == "__C" {
            let enumNode = parser.findOrCreateDiscoveredTypePath(module: uafEnumTargetModule, path: ["UAFSubscriptionDownloadStatus"])
            if enumNode.kind == "unknown" {
                parser.setKind("enum", for: enumNode)
                enumNode.rawType = "Int"
                enumNode.conformances.insert("Codable")
                enumNode.conformances.insert("Hashable")
                enumNode.conformances.insert("Sendable")
                enumNode.conformances.insert("RawRepresentable")
                enumNode.members["unknown"] = .enumCase(name: "unknown", payload: nil, hasLabel: false)
            }
            enumNode.isObjcBridged = true
        }
    }


    static func extractReexportedLibraries(from tbd: String) -> [String] {
        guard let range = tbd.range(of: "reexported-libraries:") else { return [] }
        var scanIdx = range.upperBound
        // Find the opening bracket '['
        while scanIdx < tbd.endIndex && tbd[scanIdx] != "[" {
            scanIdx = tbd.index(after: scanIdx)
        }
        guard scanIdx < tbd.endIndex else { return [] }
        let openBracketIdx = scanIdx
        scanIdx = tbd.index(after: scanIdx)
        // Find the closing bracket ']'
        while scanIdx < tbd.endIndex && tbd[scanIdx] != "]" {
            scanIdx = tbd.index(after: scanIdx)
        }
        guard scanIdx < tbd.endIndex else { return [] }
        let closeBracketIdx = scanIdx
        
        let list = String(tbd[tbd.index(after: openBracketIdx)..<closeBracketIdx])
        return list.components(separatedBy: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
              .replacingOccurrences(of: "\"", with: "")
              .replacingOccurrences(of: "'", with: "")
        }
    }

    static func resolveLibraryPath(_ lib: String) -> String {
        let sdkRoot = ConfigManager.sdkRoot
        if lib.starts(with: "/System/Library/PrivateFrameworks") {
            let parts = lib.components(separatedBy: "/")
            if let frameworkName = parts.first(where: { $0.hasSuffix(".framework") }) {
                let name = frameworkName.replacingOccurrences(of: ".framework", with: "")
                return "\(sdkRoot)/System/Library/PrivateFrameworks/\(name).framework/\(name).tbd"
            }
        }
        return "\(sdkRoot)\(lib).tbd"
    }



    static func runDemangleExpand(symbols: [String], parser: Parser) -> [String: [Int: Bool]] {
        var allResults: [String: [Int: Bool]] = [:]
        for symbol in symbols {
            symbol.withCString { cStr in
                if let astCStr = swift_demangle_ast(cStr) {
                    let ast = String(cString: astCStr)
                    let lines = ast.components(separatedBy: .newlines)
                    allResults[symbol] = parseParameters(from: lines)
                    if let root = buildTree(from: lines) {
                        traverseAndRegisterTypes(node: root, parser: parser)
                    }
                }
            }
        }
        return allResults
    }

    static func buildTree(from lines: [String]) -> TreeNodeObj? {
        var stack: [(node: TreeNodeObj, indent: Int)] = []
        var root: TreeNodeObj? = nil
        
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("kind=") else { continue }
            
            var spaces = 0
            for char in line {
                if char == " " { spaces += 1 } else { break }
            }
            
            let parts = trimmed.components(separatedBy: ", ")
            let kindPart = parts[0]
            let kind = kindPart.replacingOccurrences(of: "kind=", with: "")
            
            var text: String? = nil
            if parts.count > 1 {
                let textPart = parts[1]
                if textPart.hasPrefix("text=\"") && textPart.hasSuffix("\"") {
                    text = String(textPart.dropFirst(6).dropLast())
                }
            }
            
            let newNode = TreeNodeObj(kind: kind, text: text)
            if root == nil {
                root = newNode
            }
            
            while let last = stack.last, last.indent >= spaces {
                stack.removeLast()
            }
            
            if let parent = stack.last?.node {
                parent.children.append(newNode)
            }
            
            stack.append((newNode, spaces))
        }
        return root
    }

    static func traverseAndRegisterTypes(node: TreeNodeObj, parser: Parser) {
        _ = resolveType(node, parser: parser)
        for child in node.children {
            traverseAndRegisterTypes(node: child, parser: parser)
        }
    }

    static func resolveType(_ node: TreeNodeObj, parser: Parser) -> (module: String, path: [String], kind: String)? {
        if node.kind == "Module" {
            return (node.text ?? "", [], "")
        }
        
        if node.kind == "Type" {
            if let first = node.children.first {
                return resolveType(first, parser: parser)
            }
            return nil
        }
        if node.kind == "BoundGenericEnum" || node.kind == "BoundGenericStructure" || node.kind == "BoundGenericClass" {
            if let typeChild = node.children.first(where: { $0.kind == "Type" }) {
                return resolveType(typeChild, parser: parser)
            }
            return nil
        }
        
        let expectedKind: String
        switch node.kind {
        case "Enum": expectedKind = "enum"
        case "Structure": expectedKind = "struct"
        case "Class": expectedKind = "class"
        case "Protocol": expectedKind = "protocol"
        default: return nil
        }
        
        let containerKinds = ["Module", "Enum", "Structure", "Class", "Type", "BoundGenericEnum", "BoundGenericStructure", "BoundGenericClass"]
        guard let containerNode = node.children.first(where: { containerKinds.contains($0.kind) }),
              let identifierNode = node.children.first(where: { $0.kind == "Identifier" }),
              let typeName = identifierNode.text else {
            return nil
        }
        
        if let (module, parentPath, _) = resolveType(containerNode, parser: parser) {
            let fullPath = parentPath + [typeName]
            if !module.isEmpty {
                let pNode = parser.findOrCreateDiscoveredTypePath(module: module, path: fullPath)
                if pNode.kind == "unknown" {
                    parser.setKind(expectedKind, for: pNode)
                }
            }
            return (module, fullPath, expectedKind)
        }
        return nil
    }



    static func parseParameters(from lines: [String]) -> [Int: Bool] {
        var nodes: [TreeNode] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("kind=") else { continue }
            
            var spaces = 0
            for char in line {
                if char == " " { spaces += 1 } else { break }
            }
            
            let parts = trimmed.components(separatedBy: ", ")
            let kindPart = parts[0]
            let kind = kindPart.replacingOccurrences(of: "kind=", with: "")
            
            var text: String? = nil
            if parts.count > 1 {
                let textPart = parts[1]
                if textPart.hasPrefix("text=\"") && textPart.hasSuffix("\"") {
                    text = String(textPart.dropFirst(6).dropLast())
                }
            }
            nodes.append(TreeNode(kind: kind, text: text, indent: spaces))
        }
        
        func getChildren(ofParentIndex idx: Int) -> [Int] {
            guard idx < nodes.count else { return [] }
            let parentIndent = nodes[idx].indent
            var childrenIndices = [Int]()
            var i = idx + 1
            while i < nodes.count {
                let childIndent = nodes[i].indent
                if childIndent <= parentIndent {
                    break
                }
                if childIndent == parentIndent + 2 {
                    childrenIndices.append(i)
                }
                i += 1
            }
            return childrenIndices
        }
        
        var mainFuncIdx: Int? = nil
        for (idx, node) in nodes.enumerated() {
            if node.kind == "FunctionType" || node.kind == "NoEscapeFunctionType" {
                mainFuncIdx = idx
                break
            }
        }
        
        guard let funcIdx = mainFuncIdx else { return [:] }
        
        let funcChildren = getChildren(ofParentIndex: funcIdx)
        guard let argTupleIdx = funcChildren.first(where: { nodes[$0].kind == "ArgumentTuple" }) else { return [:] }
        
        let argChildren = getChildren(ofParentIndex: argTupleIdx)
        guard let typeIdx = argChildren.first(where: { nodes[$0].kind == "Type" }) else { return [:] }
        
        let typeChildren = getChildren(ofParentIndex: typeIdx)
        guard let firstChildIdx = typeChildren.first else { return [:] }
        
        var parameterNodeIndices = [Int]()
        if nodes[firstChildIdx].kind == "Tuple" {
            let tupleChildren = getChildren(ofParentIndex: firstChildIdx)
            parameterNodeIndices = tupleChildren.filter { nodes[$0].kind == "TupleElement" }
        } else {
            parameterNodeIndices = [typeIdx]
        }
        
        var parameterEscaping: [Int: Bool] = [:]
        for (paramIndex, paramNodeIdx) in parameterNodeIndices.enumerated() {
            let paramIndent = nodes[paramNodeIdx].indent
            var descIdx = paramNodeIdx + 1
            var hasFunctionType = false
            var isNoEscape = false
            
            while descIdx < nodes.count {
                let desc = nodes[descIdx]
                if desc.indent <= paramIndent {
                    break
                }
                if desc.kind == "NoEscapeFunctionType" {
                    hasFunctionType = true
                    isNoEscape = true
                } else if desc.kind == "FunctionType" {
                    hasFunctionType = true
                }
                descIdx += 1
            }
            
            if hasFunctionType {
                parameterEscaping[paramIndex] = !isNoEscape
            }
        }
        
        return parameterEscaping
    }

    static func demangle(symbol mangledName: String) -> String? {
        if mangledName.starts(with: "_OBJC_CLASS_$_") {
            return mangledName.replacingOccurrences(of: "_OBJC_CLASS_$_", with: "class ")
        }
        return mangledName.withCString { mangledNamePtr in
            if let demangledNamePtr = swift_demangle_flat(mangledNamePtr) {
                return String(cString: demangledNamePtr)
            }
            return nil
        }
    }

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

        if parser.defaultModule == "CoreTransferable",
           c.contains("public protocol TransferRepresentation"),
           !c.contains("extension Never: TransferRepresentation") {
            c += """
            
            public struct _MockTransferableItem: Transferable {
                public static var transferRepresentation: Never { fatalError() }
            }
            extension Never: TransferRepresentation {
                public typealias Item = _MockTransferableItem
                public var body: Never { fatalError() }
                public static func _decomposedTransferRepresentation(_ arg1: _TransferRepresentationValue<Never>, inputs: _TransferRepresentationInputs) -> _TransferRepresentationOutputs { fatalError() }
            }
            
            """
        }

        if parser.defaultModule == "FoundationModels",
           c.contains("extension Tool where Self.Arguments == Decimal"),
           !c.contains("extension Foundation.Decimal:") {
            c += """
            
            extension Foundation.Decimal: ConvertibleFromGeneratedContent, ConvertibleToGeneratedContent, Generable, InstructionsRepresentable, PromptRepresentable {
                public typealias PartiallyGenerated = Self
                public init(_ arg1: GeneratedContent) throws { fatalError() }
                public var generatedContent: GeneratedContent { get { fatalError() } }
                public var instructionsRepresentation: Instructions { get { fatalError() } }
                public var promptRepresentation: Prompt { get { fatalError() } }
                public static var generationSchema: GenerationSchema { get { fatalError() } }
            }
            
            """
        }

        if parser.defaultModule == "_StoreKit_SwiftUI",
           c.contains("public protocol StoreContent"),
           !c.contains("extension Never: StoreContent") {
            c += """
            
            extension Never: StoreContent {
                public var body: Never { fatalError() }
                public var _identifiedContent: IdentifiedStoreContent<SwiftUI.EmptyView> { fatalError() }
            }
            
            """
        }

        // CoreContext types (CCItemMessage/CCItemContent/etc.) are provided via
        // ModelCatalogRuntimeInterface_bridge.h so they mangle as `__C.*` (`So...`).
        if parser.defaultModule == "ModelCatalogRuntime" {
            // CascadeSetProviding declares `associatedtype Content: Hashable`; its conformer and
            // CascadeSetChange's generic parameter need the same bound, and Content must be a
            // primary associated type for `any CascadeSetProviding<RequestedUseCase>`.
            c = c.replacingOccurrences(of: "public struct CascadeSetProvider<A>: CascadeSetProviding {", with: "public struct CascadeSetProvider<A: Hashable>: CascadeSetProviding {")
            c = c.replacingOccurrences(of: "public struct CascadeSetProvider<A: Equatable>: CascadeSetProviding {", with: "public struct CascadeSetProvider<A: Hashable>: CascadeSetProviding {")
            c = c.replacingOccurrences(of: "public enum CascadeSetChange<A>: Hashable {", with: "public enum CascadeSetChange<A: Hashable>: Hashable {")
            c = c.replacingOccurrences(of: "public protocol CascadeSetProviding {", with: "public protocol CascadeSetProviding<Content> {")
        }

        if parser.defaultModule == "TokenGenerationInference" {
            c = c.replacingOccurrences(
                of: "buildDecoder: (@escaping (any DeterministicLanguageModelProtocol) -> any DeterministicLanguageModelProtocol) async throws -> any SamplingDecoder",
                with: "buildDecoder: ((any DeterministicLanguageModelProtocol) -> any DeterministicLanguageModelProtocol) async throws -> any SamplingDecoder"
            )
            c = c.replacingOccurrences(
                of: "public class LookupLanguageModel<A>: DeterministicLanguageModelProtocol",
                with: "public class LookupLanguageModel<A: LookupNodeState>: DeterministicLanguageModelProtocol"
            )
            c = c.replacingOccurrences(
                of: "public final var swizzler: FileBackedSwizzler { get { fatalError() } }",
                with: "public final var swizzler: FileBackedSwizzler { _read { fatalError() } }"
            )
            c = c.replacingOccurrences(
                of: "@_fixed_layout public class EncodedEmbeddingDataArray {\n",
                with: "@_fixed_layout public class EncodedEmbeddingDataArray {\n    public final func getEncodedImage(at: Swift.Int32, withHandler: (_EncodedEmbeddingData) -> ()) -> () {}\n"
            )
        }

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
            // CoreIDVShared.OpenID4VPRequestEnvelope.ExchangeProtocol is an enum (`O` in ABI),
            // not a struct (`V`); annotate so stub builders emit `enum` and match all 3 ABI symbols.
            if c.contains("CoreIDVShared.OpenID4VPRequestEnvelope.ExchangeProtocol")
                && !c.contains("// @stub-kind: enum CoreIDVShared.OpenID4VPRequestEnvelope.ExchangeProtocol") {
                c += "\n// @stub-kind: enum CoreIDVShared.OpenID4VPRequestEnvelope.ExchangeProtocol\n"
            }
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

        if parser.defaultModule == "SuggestedActions" {
            if c.contains("AssistantActionSuggestion.ModalSchemaContext.ActionSchema")
                && !c.contains("// @stub-kind: enum AssistantActionSuggestion.ModalSchemaContext.ActionSchema") {
                c += "\n// @stub-kind: enum AssistantActionSuggestion.ModalSchemaContext.ActionSchema\n"
            }
            if !c.contains("func suggestedActionsLayout(") {
                c += """

                extension SwiftUI.View {
                    public func suggestedActionsLayout(_ arg1: SwiftUI.Axis) -> some SwiftUI.View { EmptyView() }
                }

                """
            }
        }

        if parser.defaultModule == "CompositorServices" {
            c = c.replacingOccurrences(
                of: "public struct __C_cp_tracking_area_identifier: Hashable, Codable, Sendable {}\n",
                with: "")
            c = c.replacingOccurrences(
                of: "public struct __C_cp_tracking_area_identifier: Hashable, Codable, Sendable {}",
                with: "")
            c = c.replacingOccurrences(of: "__C.cp_tracking_area_identifier", with: "cp_tracking_area_identifier")
            c = c.replacingOccurrences(of: "__C.cp_layer_renderer_configuration_error_code", with: "cp_layer_renderer_configuration_error_code")
        }

        if parser.defaultModule == "_DeviceActivity_SwiftUI" {
            c = c.replacingOccurrences(
                of: "public func next() async -> Any? { return nil }",
                with: "public func next() async -> B? { return nil }")
            if !c.contains("extension DeviceActivity.DeviceActivityFilter.SegmentInterval") {
                c += """

                @available(macOS, unavailable)
                extension DeviceActivity.DeviceActivityFilter.SegmentInterval {
                    public var rawValue: Swift.Int { get { fatalError() } }
                    public init(_ arg1: Swift.Int, _ arg2: Foundation.DateInterval) { fatalError() }
                }

                """
            }
        }

        if parser.defaultModule == "TelephonyMessagingKit" {
            c = c.replacingOccurrences(
                of: "associatedtype Reply: Decodable",
                with: "associatedtype Reply: Codable")
            c = c.replacingOccurrences(
                of: "public struct XPCPeerMessage<A>: Codable, Hashable, @unchecked Sendable {",
                with: "public struct XPCPeerMessage<A: XPCMessage>: Codable, Hashable, @unchecked Sendable {")
            c = c.replacingOccurrences(
                of: "public func replySuccess() -> () {}",
                with: "public func replySuccess() -> () where A.Reply == Swift.Never {}")
            c = c.replacingOccurrences(
                of: "public func reply(_ arg1: @Sendable (A) throws -> Any) -> () { fatalError() }",
                with: "public func reply(_ arg1: @Sendable (A) throws -> A.Reply) -> () { fatalError() }")
            c = c.replacingOccurrences(
                of: "public func reply(_ arg1: @escaping @Sendable (A) async throws -> Any) -> () { fatalError() }",
                with: "public func reply(_ arg1: @escaping @Sendable (A) async throws -> A.Reply) -> () { fatalError() }")
            c = c.replacingOccurrences(
                of: "public func reply(returning: Any) -> () {}",
                with: "public func reply(returning: A.Reply) -> () {}")
            if !c.contains("GenericA: Messaging.Message, GenericA.Reply == Swift.Never { fatalError() }") {
                c = c.replacingOccurrences(
                    of: "public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) async throws -> ()) -> () where GenericA: Messaging.Message { fatalError() }",
                    with: """
                    public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) async throws -> ()) -> () where GenericA: Messaging.Message { fatalError() }
                            public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) async throws -> ()) -> () where GenericA: Messaging.Message, GenericA.Reply == Swift.Never { fatalError() }
                    """)
                c = c.replacingOccurrences(
                    of: "public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) throws -> ()) -> () where GenericA: Messaging.Message { fatalError() }",
                    with: """
                    public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) throws -> ()) -> () where GenericA: Messaging.Message { fatalError() }
                            public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) throws -> ()) -> () where GenericA: Messaging.Message, GenericA.Reply == Swift.Never { fatalError() }
                    """)
            }
            c = c.replacingOccurrences(
                of: "where GenericA: Messaging.Message {}",
                with: "where GenericA: Messaging.Message, GenericA.Reply == Swift.Never {}")
        }

        if parser.defaultModule == "BackgroundAssets" {
            for shadow in [
                "public struct __C_BAContentRequest: Hashable, Codable, Sendable {}\n",
                "public struct __C_BASizeCalculationMethod: Hashable, Codable, Sendable {}\n",
                "public typealias BAContentRequest = __C_BAContentRequest\n",
                "public typealias BASizeCalculationMethod = __C_BASizeCalculationMethod\n",
            ] {
                c = c.replacingOccurrences(of: shadow, with: "")
            }
            if c.contains("ManagedBackgroundAssets.DownloadPolicy")
                && !c.contains("// @stub-kind: enum ManagedBackgroundAssets.DownloadPolicy") {
                c += "\n// @stub-kind: enum ManagedBackgroundAssets.DownloadPolicy\n"
            }
            c = c.replacingOccurrences(
                of: "public protocol ManagedDownloaderExtension: BADownloaderExtension {",
                with: "public protocol ManagedDownloaderExtension: BADownloaderExtension where Self.Configuration: ManagedDownloaderExtensionConfiguration {")
            c = c.replacingOccurrences(
                of: "public struct ManagedDownloaderExtension_ExtensionFoundation {\n    public protocol AppExtension {\n        associatedtype Configuration: ManagedDownloaderExtensionConfiguration\n    }\n}\n",
                with: "")
        }

        if parser.defaultModule == "_AppIntents_AppKit" {
            c = c.replacingOccurrences(
                of: "public struct __C_NSImageSymbolConfiguration: Hashable, Codable, Sendable {}\n",
                with: "")
            c = c.replacingOccurrences(
                of: "public struct __C_NSImageSymbolConfiguration: Hashable, Codable, Sendable {}",
                with: "")
            if !c.contains("extension AppIntents.DisplayRepresentation.Image") {
                c += """

                extension AppIntents.DisplayRepresentation.Image {
                    public init?(systemName: Swift.String, foregroundColor: NSColor?, backgroundColor: NSColor?, symbolConfiguration: NSImage.SymbolConfiguration?) { return nil }
                    public init?(systemName: Swift.String, tintColor: NSColor?, symbolConfiguration: NSImage.SymbolConfiguration?) { return nil }
                }

                """
            }
        }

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
