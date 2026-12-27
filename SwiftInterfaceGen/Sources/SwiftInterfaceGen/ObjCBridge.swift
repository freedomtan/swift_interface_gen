import Foundation

extension SwiftInterfaceGen {
    static func appendOverlayObjCClassStubs(
        to aliasedCode: inout String,
        module: String,
        publicHeaderTypes: Set<String>,
        parser: Parser
    ) {
        var emittedStubs = Set<String>()
        if let moduleNodes = parser.modules[module]?.nestedTypes.values.sorted(by: { $0.name < $1.name }) {
            for node in moduleNodes where node.isObjcBridged && node.kind != "enum" && !publicHeaderTypes.contains(node.name) {
                if aliasedCode.containsWord(node.name) &&
                   !aliasedCode.contains("class \(node.name)") &&
                   emittedStubs.insert(node.name).inserted {
                    aliasedCode += "open class \(node.name): NSObject {}\n"
                }
            }
        }
        if let cNodes = parser.modules["__C"]?.nestedTypes.values.sorted(by: { $0.name < $1.name }) {
            for node in cNodes where (node.name.hasPrefix("NS") || node.name.hasPrefix("_NS")) && !publicHeaderTypes.contains(node.name) {
                if aliasedCode.containsWord(node.name) &&
                   !aliasedCode.contains("class \(node.name)") &&
                   !aliasedCode.contains("struct \(node.name)") &&
                   !aliasedCode.contains("typealias \(node.name) ") &&
                   emittedStubs.insert(node.name).inserted {
                    aliasedCode += "open class \(node.name): NSObject {}\n"
                }
            }
        }
        for stubName in emittedStubs.sorted(by: { $0.count > $1.count }) {
            aliasedCode = aliasedCode.replacingOccurrences(of: "__C.\(stubName)", with: stubName)
        }
    }

    // Writes "<Module>Interface_bridge.h"/".m" for any ObjC-bridged types (So-prefix
    // extension symbols) — consumed by orchestrate.py/verify_public.py (-import-objc-header)
    // and by selfAlignInterface()'s own compile pass (see the call site in main()).
    static func writeObjcBridgeFiles(parser: Parser, currentModule: String, swiftCode: String = "") {
        if ConfigManager.underlyingModuleFrameworks.contains(currentModule) {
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
}
