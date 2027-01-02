import XCTest
@testable import SwiftInterfaceGen

final class SwiftInterfaceGenTests: XCTestCase {
    func testParserBasic() throws {
        let parser = Parser()
        parser.defaultModule = "ModelCatalog"
        parser.primaryTargetModule = "ModelCatalog"
        parser.modules["ModelCatalog"] = TypeNode(name: "ModelCatalog")

        let symbols: [(mangled: String, demangled: String)] = [
            ("_$s12ModelCatalog7UseCaseV", "ModelCatalog.UseCase"),
            ("_$s12ModelCatalog7UseCaseV10identifierAA0cD10IdentifierVvg",
             "ModelCatalog.UseCase.identifier.getter : ModelCatalog.UseCaseIdentifier"),
        ]
        // Mirror main.swift's processSymbols() pipeline order: nominal-type discovery, then
        // precompute, then parse. Calling parse() alone leaves the type node without its
        // metadata and the member silently dropped.
        parser.discoverNominalTypes(
            demangledMap: symbols.map { (mangled: $0.mangled, demangled: $0.demangled) },
            currentModule: "ModelCatalog")
        for s in symbols { parser.precompute(demangled: s.demangled) }
        for s in symbols {
            parser.parse(mangled: s.mangled, demangled: s.demangled, currentModule: "ModelCatalog")
        }

        let output = parser.generateAll()
        XCTAssertTrue(output.contains("struct UseCase"))
        XCTAssertTrue(output.contains("var identifier: UseCaseIdentifier { get { fatalError() } }"))
    }

    func testProtocol() throws {
        let parser = Parser()
        parser.defaultModule = "ModelCatalog"
        parser.primaryTargetModule = "ModelCatalog"
        parser.modules["ModelCatalog"] = TypeNode(name: "ModelCatalog")

        let symbols: [(mangled: String, demangled: String)] = [
            ("_$s12ModelCatalog8LLMModelMp", "protocol descriptor for ModelCatalog.LLMModel"),
        ]
        parser.discoverNominalTypes(
            demangledMap: symbols.map { (mangled: $0.mangled, demangled: $0.demangled) },
            currentModule: "ModelCatalog")
        for s in symbols { parser.precompute(demangled: s.demangled) }
        for s in symbols {
            parser.parse(mangled: s.mangled, demangled: s.demangled, currentModule: "ModelCatalog")
        }

        let output = parser.generateAll()
        XCTAssertTrue(output.contains("protocol LLMModel"))
    }

    func testPackRegexRespectsWordBoundary() {
        let parser = Parser()
        parser.defaultModule = "BackgroundAssets"
        let input = """
        extension BAAssetPack {}
        public func f() -> AssetPack { fatalError() }
        public func g(_ p: Predicate<Pack{A}>) -> () {}
        """
        let result = SwiftInterfaceGen.applyGenericSyntaxCleanupPassOne(input)
        XCTAssertTrue(result.contains("extension BAAssetPack {}"))
        XCTAssertTrue(result.contains("-> AssetPack { fatalError() }"))
        XCTAssertTrue(result.contains("Predicate<Any>"))
    }

    func testDefaultModuleStrippingRespectsWordBoundary() {
        let parser = Parser()
        parser.defaultModule = "BackgroundAssets"
        let input = "public var a: BackgroundAssets.AssetPack\npublic var b: ManagedBackgroundAssets.DownloadPolicy"
        let result = SwiftInterfaceGen.shieldAndNormalizeModulePrefixes(input, parser: parser)
        XCTAssertTrue(result.contains("public var a: AssetPack"))
        XCTAssertTrue(result.contains("ManagedBackgroundAssets.DownloadPolicy"))
    }

    func testExistentialCompositionParenthesizing() {
        let parser = Parser()
        parser.defaultModule = "SwiftUICore"
        let metatype = parser.simplifyType("any P1 & P2.Type?")
        XCTAssertEqual(metatype, "(any P1 & P2).Type?")
        let optionalComp = parser.simplifyType("any P1 & P2?")
        XCTAssertEqual(optionalComp, "(any P1 & P2)?")
    }

    func testClangNestedGenericDiscovery() {
        let parser = Parser()
        parser.defaultModule = "ShazamKit"
        parser.precompute(demangled: "static __C.SHSignature.CompareQuery.alignment.getter : __C.SHSignature.CompareQuery<Swift.Range<Swift.Double>>")
        XCTAssertEqual(parser.discoveredGenerics["__C.SHSignature.CompareQuery"], 1)
        XCTAssertEqual(parser.discoveredGenerics["SHSignature.CompareQuery"], 1)
    }

    func testNonPrimitiveEnumRawTypeRendering() {
        let parser = Parser()
        parser.defaultModule = "WorkoutKit"
        let enumNode = TypeNode(name: "APIEndpoint")
        enumNode.kind = "enum"
        enumNode.rawType = "NSString"
        enumNode.conformances = ["Hashable", "RawRepresentable"]
        enumNode.members["case_a"] = .enumCase(name: "errorOnSave", payload: nil, hasLabel: false)
        enumNode.members["init(rawValue: NSString)"] = .initializer("init?(rawValue: NSString)")
        let code = enumNode.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public enum APIEndpoint: Hashable, RawRepresentable {"))
        XCTAssertFalse(code.contains(": Hashable, NSString"))
        XCTAssertTrue(code.contains("public var rawValue: NSString { get { fatalError() } }"))
    }

    func testStdlibTypeExtensionClangNestedGenericRendering() {
        let parser = Parser()
        parser.defaultModule = "ShazamKit"
        parser.primaryTargetModule = "ShazamKit"
        let mod = TypeNode(name: "ShazamKit")
        parser.modules["ShazamKit"] = mod
        let extNode = TypeNode(name: "SHSignature_CompareQuery")
        extNode.parent = mod
        extNode.kind = "struct"
        mod.nestedTypes["SHSignature_CompareQuery"] = extNode
        parser.stdlibTypeExtensions["SHSignature_CompareQuery"] = (
            module: "__C",
            stdlibType: "SHSignature",
            displayName: "CompareQuery"
        )
        parser.precompute(demangled: "static __C.SHSignature.CompareQuery.alignment.getter : __C.SHSignature.CompareQuery<Swift.Range<Swift.Double>>")
        let output = parser.generateAll()
        XCTAssertTrue(extNode.isGeneric)
        XCTAssertTrue(output.contains("extension SHSignature {"))
        XCTAssertTrue(output.contains("public struct CompareQuery<A>"))
        XCTAssertFalse(output.contains("public struct CompareQuery<Any>"))
    }

    func testNoncopyableAsyncGetterSuppressed() {
        let parser = Parser()
        parser.defaultModule = "CoreAIRuntime"
        let node = TypeNode(name: "AsyncMutableValue")
        node.kind = "struct"
        node.asyncGetterMembers.insert("pixelBuffer")
        node.asyncGetterMembers.insert("ndArray")
        node.members["pixelBuffer"] = .property(name: "pixelBuffer", type: "CVMutablePixelBuffer?", isReadOnly: true, isStatic: false)
        node.members["ndArray"] = .property(name: "ndArray", type: "NDArray?", isReadOnly: true, isStatic: false)
        let code = node.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public var pixelBuffer: CVMutablePixelBuffer? { get { return nil } }"))
        XCTAssertTrue(code.contains("public var ndArray: NDArray? { get async { return nil } }"))
    }

    func testAttributedStringKeyValueSynthesis() {
        let parser = Parser()
        parser.defaultModule = "LinkPresentation"
        let structNode = TypeNode(name: "OverrideThemeAttribute")
        structNode.kind = "struct"
        structNode.conformances = ["AttributedStringKey"]
        structNode.members["name"] = .property(name: "name", type: "Swift.String", isReadOnly: true, isStatic: true)
        let structCode = structNode.generateCode(indent: "", parser: parser)
        XCTAssertTrue(structCode.contains("public typealias Value = Bool"))

        let enumNode = TypeNode(name: "AdjustedPitchAttribute")
        enumNode.kind = "enum"
        enumNode.conformances = ["AttributedStringKey", "ObjectiveCConvertibleAttributedStringKey"]
        enumNode.members["value(for:)"] = .method(name: "value", signature: "value(for: NSNumber) throws -> Swift.Double", isStatic: true)
        let enumCode = enumNode.generateCode(indent: "", parser: parser)
        XCTAssertTrue(enumCode.contains("public typealias Value = Swift.Double"))
        XCTAssertFalse(enumCode.contains("public typealias Value = Bool"))
    }

    func testTransferableRepresentationSynthesis() {
        let parser = Parser()
        parser.defaultModule = "LinkPresentation"
        let node = TypeNode(name: "LinkMetadata")
        node.kind = "struct"
        node.conformances = ["CoreTransferable.Transferable"]
        node.members["transferRepresentation"] = .property(name: "transferRepresentation", type: "some Sendable", isReadOnly: true, isStatic: true)
        let code = node.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public static var transferRepresentation: some CoreTransferable.TransferRepresentation { CoreTransferable.ProxyRepresentation(exporting: { (_: Self) in \"\" }) }"))
    }

    func testSameModuleUnconstrainedAssociatedTypeSynthesis() {
        let parser = Parser()
        parser.defaultModule = "GameController"
        let mod = TypeNode(name: "GameController")
        parser.modules["GameController"] = mod
        let proto = TypeNode(name: "GCPhysicalInputElementTypedName")
        proto.kind = "protocol"
        proto.members["associatedtype PhysicalInputElement"] = .associatedType("associatedtype PhysicalInputElement")
        mod.nestedTypes["GCPhysicalInputElementTypedName"] = proto

        let conformer = TypeNode(name: "GCAxisElementName")
        conformer.kind = "struct"
        conformer.conformances = ["GCPhysicalInputElementTypedName"]
        let code = conformer.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public typealias PhysicalInputElement = Any"))
    }

    func testDuplicateRenderedEqualityDeduplicated() {
        let parser = Parser()
        parser.defaultModule = "WeatherKit"
        let node = TypeNode(name: "Forecast")
        node.kind = "struct"
        node.conformances = ["Equatable"]
        node.members["eq1"] = .method(name: "==", signature: "==(_ lhs: Forecast, _ rhs: Forecast) -> Swift.Bool", isStatic: true)
        node.members["eq2"] = .method(name: "==", signature: "==(lhs: Forecast, rhs: Forecast) -> Swift.Bool", isStatic: true)
        let code = node.generateCode(indent: "", parser: parser)
        let eqCount = code.components(separatedBy: "public static func == (lhs: Self, rhs: Self)").count - 1
        XCTAssertEqual(eqCount, 1)
    }

    func testSynthesizeUndeclaredSPISkipsStdlibBridgeable() {
        let input = "public struct PKDrawing: _ObjectiveCBridgeable, _UnknownSPI {\n}\n"
        let result = SwiftInterfaceGen.synthesizeUndeclaredSPITypeStubs(input)
        XCTAssertFalse(result.contains("public struct _ObjectiveCBridgeable"))
        XCTAssertTrue(result.contains("public struct _UnknownSPI"))
    }

    func testDeduplicateFallbackTypealiases() {
        let input = """
        public struct VectorizedAreaPlotContent<A> {
            public typealias DataElement = A.Element
            public typealias DataElement = Any
        }
        public struct ConfidenceAttribute {
            public typealias Value = Double
            public typealias Value = Bool
        }
        public struct GCAxisElementName {
            public typealias PhysicalInputElement = Any
        }
        """
        let result = SwiftInterfaceGen.deduplicateFallbackTypealiases(input)
        XCTAssertTrue(result.contains("public typealias DataElement = A.Element"))
        XCTAssertFalse(result.contains("public typealias DataElement = Any"))
        XCTAssertTrue(result.contains("public typealias Value = Double"))
        XCTAssertFalse(result.contains("public typealias Value = Bool"))
        XCTAssertTrue(result.contains("public typealias PhysicalInputElement = Any"))
    }

    func testNSURLSessionAuthChallengeDispositionRename() {
        let input = "func handle() async -> (NSURLSessionAuthChallengeDisposition, NSURLCredential?)"
        let parser = Parser()
        parser.defaultModule = "BackgroundAssets"
        let post = SwiftInterfaceGen.postProcess(input, parser: parser)
        XCTAssertTrue(post.contains("URLSession.AuthChallengeDisposition"))
        XCTAssertFalse(post.contains("URLSessionAuthChallengeDisposition"))
    }

    func testTransferableClassUsesClassNameInsteadOfSelf() {
        let parser = Parser()
        parser.defaultModule = "WebKit"
        let node = TypeNode(name: "WebPage")
        node.kind = "class"
        node.conformances = ["CoreTransferable.Transferable"]
        node.members["transferRepresentation"] = .property(name: "transferRepresentation", type: "some Sendable", isReadOnly: true, isStatic: true)
        let code = node.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("ProxyRepresentation(exporting: { (_: WebPage) in \"\" })"))
    }

    func testResultSecondParamInfersSwiftErrorBound() {
        let parser = Parser()
        parser.defaultModule = "ManagedAppDistribution"
        let node = TypeNode(name: "SyncXPCResult")
        node.kind = "struct"
        node.isGeneric = true
        parser.discoveredGenerics["SyncXPCResult"] = 2
        node.members["asResult"] = .method(name: "asResult", signature: "asResult() -> Swift.Result<A, B>", isStatic: false)
        let code = node.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public struct SyncXPCResult<A, B: Swift.Error>"))
    }

    func testProtocolAssociatedTypeBoundPropagatesToGenericConformer() {
        let parser = Parser()
        parser.defaultModule = "AppIntentsTypeSupport"
        let mod = TypeNode(name: "AppIntentsTypeSupport")
        parser.modules["AppIntentsTypeSupport"] = mod

        let proto = TypeNode(name: "ContainerElementResolving")
        proto.kind = "protocol"
        proto.members["associatedtype TargetType"] = .associatedType("associatedtype TargetType: IntentValueConvertible")
        proto.members["resolve"] = .method(name: "resolve", signature: "resolve() throws -> Self.TargetType", isStatic: false)
        mod.nestedTypes["ContainerElementResolving"] = proto

        let conformer = TypeNode(name: "OneToOneElementResolver")
        conformer.kind = "struct"
        conformer.isGeneric = true
        conformer.conformances = ["ContainerElementResolving"]
        parser.discoveredGenerics["OneToOneElementResolver"] = 3
        conformer.members["resolve"] = .method(name: "resolve", signature: "resolve() throws -> C", isStatic: false)
        mod.nestedTypes["OneToOneElementResolver"] = conformer

        let code = conformer.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public struct OneToOneElementResolver<A, B, C: IntentValueConvertible>"))
    }

    func testTaskSuccessNestedTypeGetsUncheckedSendable() {
        let parser = Parser()
        parser.defaultModule = "_CoreSpotlight_FoundationModels"
        let mod = TypeNode(name: "_CoreSpotlight_FoundationModels")
        parser.modules["_CoreSpotlight_FoundationModels"] = mod

        let native = TypeNode(name: "Native")
        native.kind = "struct"
        let resp = TypeNode(name: "QueryResponse")
        resp.kind = "struct"
        native.nestedTypes["QueryResponse"] = resp
        mod.nestedTypes["Native"] = native

        let query = TypeNode(name: "SpotlightAgentQuery")
        query.kind = "struct"
        query.members["executeCancellable"] = .method(name: "executeCancellable", signature: "executeCancellable(timeoutMs: Swift.Double?) -> Task<Native.QueryResponse, Swift.Error>", isStatic: false)
        mod.nestedTypes["SpotlightAgentQuery"] = query

        parser.applyTypeFixups()
        XCTAssertTrue(resp.hasConformance("@unchecked Sendable"))
    }

    func testMissingTransferableAndInstanceDisplayRepresentableSynthesized() {
        let parser = Parser()
        parser.defaultModule = "_Contacts_AppIntents"
        let node = TypeNode(name: "CNPostalAddressEntity")
        node.kind = "struct"
        node.conformances = ["CoreTransferable.Transferable", "AppIntents.InstanceDisplayRepresentable"]
        let code = node.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public static var transferRepresentation: some CoreTransferable.TransferRepresentation"))
        XCTAssertTrue(code.contains("public var displayRepresentation: AppIntents.DisplayRepresentation { get { fatalError() } }"))
    }

    func testIntentValueDefaultResolverAndMakeContainerSynthesized() {
        let parser = Parser()
        parser.defaultModule = "VisualIntelligence"
        let node = TypeNode(name: "SemanticContentDescriptor")
        node.kind = "struct"
        node.conformances = ["AppIntents._IntentValue", "AppIntents.IntentValueConvertible"]
        node.members["defaultResolverSpecification"] = .property(name: "defaultResolverSpecification", type: "some Sendable", isReadOnly: true, isStatic: true)
        let code = node.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public static var defaultResolverSpecification: AppIntents.EmptyResolverSpecification<Self>"))
        XCTAssertTrue(code.contains("public func makeContainer(context: AppIntents.IntentValueContainer.ConversionContext) -> AppIntents.IntentValueContainer"))
    }

    func testAppExtensionSceneBodyNeverAndNonisolatedCodable() {
        let parser = Parser()
        parser.defaultModule = "_PhotosUI_WidgetKit"
        let modNode = TypeNode(name: "SpatialPhotoViewModifier")
        modNode.kind = "struct"
        modNode.conformances = ["Codable", "SwiftUI.ViewModifier"]
        modNode.members["init(from:)"] = .initializer("init(from: Swift.Decoder) throws")
        modNode.members["encode"] = .method(name: "encode", signature: "encode(to: Swift.Encoder) throws -> ()", isStatic: false)
        let modCode = modNode.generateCode(indent: "", parser: parser)
        XCTAssertTrue(modCode.contains("nonisolated public init(from: Swift.Decoder) throws"))
        XCTAssertTrue(modCode.contains("nonisolated public func encode(to: Swift.Encoder) throws"))

        let sceneNode = TypeNode(name: "CompositorLayer")
        sceneNode.kind = "struct"
        sceneNode.conformances = ["ExtensionKit.AppExtensionScene"]
        sceneNode.members["body"] = .property(name: "body", type: "some SwiftUI.View", isReadOnly: true, isStatic: false)
        let sceneCode = sceneNode.generateCode(indent: "", parser: parser)
        XCTAssertTrue(sceneCode.contains("public var body: Never { get { return fatalError() } }"))
    }

    func testGenericPrefixOperatorRendering() {
        let parser = Parser()
        parser.defaultModule = "RealityFoundation"
        let mod = TypeNode(name: "RealityFoundation")
        mod.kind = "module"
        mod.members["!"] = .method(name: "!", signature: "! prefix<A>(_ arg1: QueryPredicate<A>) -> QueryPredicate<A>", isStatic: false)
        parser.modules["RealityFoundation"] = mod
        let out = parser.generateAll()
        XCTAssertTrue(out.contains("public prefix func !<A>(_ arg1: QueryPredicate<A>) -> QueryPredicate<A>"))
    }

    func testNestedNSCodingClassGetsObjcExplicitName() {
        let parser = Parser()
        parser.defaultModule = "ImagePlayground"
        let mod = TypeNode(name: "ImagePlayground")
        mod.kind = "module"
        let outer = TypeNode(name: "ImagePlaygroundOptions")
        outer.kind = "class"
        outer.parent = mod
        mod.nestedTypes["ImagePlaygroundOptions"] = outer
        let inner = TypeNode(name: "XPCWrapper")
        inner.kind = "class"
        inner.baseClass = "NSObject"
        inner.conformances = ["NSCoding"]
        inner.parent = outer
        outer.nestedTypes["XPCWrapper"] = inner
        let code = inner.generateCode(indent: "    ", parser: parser)
        XCTAssertTrue(code.contains("@objc(ImagePlaygroundOptions_XPCWrapper)"))
    }

    func testNSManagedObjectUpgradeAndSetHashableBound() {
        let parser = Parser()
        parser.defaultModule = "Contacts"
        let mod = TypeNode(name: "Contacts")
        mod.kind = "module"
        parser.modules["Contacts"] = mod

        let cohort = TypeNode(name: "CNDuplicateCohort")
        cohort.kind = "class"
        cohort.baseClass = "NSObject"
        cohort.members["fetchRequest"] = .method(name: "fetchRequest", signature: "fetchRequest() -> NSFetchRequest<CNDuplicateCohort>", isStatic: true)
        mod.nestedTypes["CNDuplicateCohort"] = cohort
        parser.applyTypeFixups()
        XCTAssertEqual(cohort.baseClass, "NSManagedObject")

        let handleSet = TypeNode(name: "DuplicateHandleSet")
        handleSet.kind = "struct"
        handleSet.isGeneric = true
        parser.discoveredGenerics["DuplicateHandleSet"] = 1
        handleSet.members["contacts"] = .property(name: "contacts", type: "Set<A>", isReadOnly: false, isStatic: false)
        let code = handleSet.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public struct DuplicateHandleSet<A: Swift.Hashable>"))
    }

    func testSpanEnumInfersNonEscapableAndDropsCodableHashable() {
        let parser = Parser()
        parser.defaultModule = "AVFAudio"
        let mod = TypeNode(name: "AVFAudio")
        mod.kind = "module"
        parser.modules["AVFAudio"] = mod

        let chData = TypeNode(name: "ChannelData")
        chData.kind = "enum"
        chData.conformances = ["Codable", "Hashable", "@unchecked Sendable"]
        chData.members["float"] = .enumCase(name: "float", payload: "Span<Swift.Float>", hasLabel: false)
        mod.nestedTypes["ChannelData"] = chData

        parser.applyTypeFixups()
        XCTAssertTrue(chData.hasConformance("~Escapable"))
        XCTAssertFalse(chData.hasConformance("Codable"))
        XCTAssertFalse(chData.hasConformance("Hashable"))
    }

    func testSynthesizeUndeclaredSPISkipsUnderscoreFunctions() {
        let input = "public func _EXBootstrapExtensionKit() -> () {}\n"
        let out = SwiftInterfaceGen.synthesizeUndeclaredSPITypeStubs(input)
        XCTAssertFalse(out.contains("public struct _EXBootstrapExtensionKit"))
    }

    func testTransitiveHashableSynthesizedOnPlainClass() {
        let parser = Parser()
        parser.defaultModule = "PhotosUI"
        let mod = TypeNode(name: "PhotosUI")
        mod.kind = "module"
        parser.modules["PhotosUI"] = mod

        let proto = TypeNode(name: "PVSHostDelegate")
        proto.kind = "protocol"
        proto.conformances = ["Hashable"]
        mod.nestedTypes["PVSHostDelegate"] = proto

        let cls = TypeNode(name: "PVSAlbumHostDelegate")
        cls.kind = "class"
        cls.conformances = ["PVSHostDelegate"]
        mod.nestedTypes["PVSAlbumHostDelegate"] = cls

        let code = cls.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public func hash(into hasher: inout Hasher)"))
        XCTAssertTrue(code.contains("public static func ==(_ lhs: PVSAlbumHostDelegate, _ rhs: PVSAlbumHostDelegate)"))
    }

    func testStaticPropertyShadowingNestedTypeSkipped() {
        let parser = Parser()
        parser.defaultModule = "ComputeGraph"
        let stateDef = TypeNode(name: "StateDefinition")
        stateDef.kind = "struct"
        let opts = TypeNode(name: "Options")
        opts.kind = "struct"
        stateDef.nestedTypes["Options"] = opts
        stateDef.members["static Options"] = .property(name: "Options", type: "StateDefinition.Options", isReadOnly: true, isStatic: true)
        let code = stateDef.generateCode(indent: "", parser: parser)
        XCTAssertFalse(code.contains("public static var Options"))
        XCTAssertTrue(code.contains("public struct Options"))
    }

    func testDefaultReturnValueClosingDelimiterCheck() {
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "Dictionary<String, UsageItemRecord>.Index"), "fatalError()")
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "Array<Int>.Index"), "fatalError()")
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "Optional<Int>.Wrapped"), "fatalError()")
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "Set<String>.Index"), "fatalError()")
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "Dictionary<String, Int>"), "[:]")
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "Array<Int>"), "[]")
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "Optional<Int>"), "nil")
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "Set<String>"), "[]")
    }

    func testQualifyShadowedEnclosingTypes() {
        let parser = Parser()
        parser.defaultModule = "ComputeGraph"
        let mod = TypeNode(name: "ComputeGraph")
        mod.kind = "module"
        parser.modules["ComputeGraph"] = mod

        let topNodeDef = TypeNode(name: "NodeDefinition")
        topNodeDef.kind = "struct"
        topNodeDef.parent = mod
        let synthesis = TypeNode(name: "Synthesis")
        synthesis.kind = "enum"
        synthesis.parent = topNodeDef
        topNodeDef.nestedTypes["Synthesis"] = synthesis
        mod.nestedTypes["NodeDefinition"] = topNodeDef

        let graph = TypeNode(name: "ComputeNodeGraph")
        graph.kind = "struct"
        graph.parent = mod
        mod.nestedTypes["ComputeNodeGraph"] = graph

        let nestedNodeDef = TypeNode(name: "NodeDefinition")
        nestedNodeDef.kind = "struct"
        nestedNodeDef.parent = graph
        graph.nestedTypes["NodeDefinition"] = nestedNodeDef

        let kindNode = TypeNode(name: "Kind")
        kindNode.kind = "enum"
        kindNode.parent = nestedNodeDef
        let localOption = TypeNode(name: "LocalOption")
        localOption.kind = "enum"
        localOption.parent = nestedNodeDef
        nestedNodeDef.nestedTypes["LocalOption"] = localOption
        nestedNodeDef.nestedTypes["Kind"] = kindNode

        let sig = "init?(converting: NodeDefinition.Synthesis, other: NodeDefinition.LocalOption)"
        let qualified = kindNode.qualifyShadowedEnclosingTypes(sig, parser: parser)
        XCTAssertTrue(qualified.contains("___SHIELDED_ComputeGraph___.NodeDefinition.Synthesis"))
        XCTAssertFalse(qualified.contains("___SHIELDED_ComputeGraph___.NodeDefinition.LocalOption"))
    }

    func testAnnotateMacOSUnavailableExtensionsAndNonObjcProtocols() {
        let parser = Parser()
        parser.defaultModule = "_DeviceActivity_SwiftUI"
        let code = """
        public protocol DeviceActivityReportScene {
            func makeConfiguration(representing: DeviceActivityResults<DeviceActivityData>)
        }
        extension DeviceActivityData {
            public func helper() {}
        }
        """
        let out = SwiftInterfaceGen.annotateMacOSUnavailableDeclarations(code, importedModules: ["DeviceActivity"], parser: parser)
        // DeviceActivityData is macOS-unavailable in DeviceActivity
        let lines = out.components(separatedBy: "\n")
        if let protoIdx = lines.firstIndex(where: { $0.contains("public protocol DeviceActivityReportScene") }) {
            XCTAssertGreaterThan(protoIdx, 0)
            XCTAssertEqual(lines[protoIdx - 1].trimmingCharacters(in: .whitespaces), "@available(macOS, unavailable)")
        } else {
            XCTFail("Missing protocol line")
        }
        if let extIdx = lines.firstIndex(where: { $0.contains("extension DeviceActivityData") }) {
            XCTAssertGreaterThan(extIdx, 0)
            XCTAssertEqual(lines[extIdx - 1].trimmingCharacters(in: .whitespaces), "@available(macOS, unavailable)")
        } else {
            XCTFail("Missing extension line")
        }
        // Must NOT annotate inside non-@objc protocol body
        if let reqIdx = lines.firstIndex(where: { $0.contains("func makeConfiguration") }) {
            XCTAssertFalse(lines[reqIdx - 1].contains("@available(macOS, unavailable)"))
        }
    }

    func testSimplifyModuleShadowedSameNameTypes() {
        let parser = Parser()
        parser.defaultModule = "_USDKit_RealityKit"
        let defaultMod = TypeNode(name: "_USDKit_RealityKit")
        defaultMod.kind = "module"
        parser.modules["_USDKit_RealityKit"] = defaultMod

        let sgMod = TypeNode(name: "ShaderGraph")
        sgMod.kind = "module"
        let sgStruct = TypeNode(name: "ShaderGraph")
        sgStruct.kind = "struct"
        sgMod.nestedTypes["ShaderGraph"] = sgStruct
        parser.modules["ShaderGraph"] = sgMod

        let code = """
        import ShaderGraph
        public struct Foo {
            public var shaderGraph: ShaderGraph.ShaderGraph { get { fatalError() } }
        }
        """
        let out = SwiftInterfaceGen.simplifyModuleShadowedSameNameTypes(code, parser: parser)
        XCTAssertTrue(out.contains("import ShaderGraph"))
        XCTAssertTrue(out.contains("import class ShaderGraph.ShaderGraph"))
        XCTAssertTrue(out.contains("public var shaderGraph: ShaderGraph {"))
        XCTAssertFalse(out.contains("shaderGraph: ShaderGraph.ShaderGraph"))
    }

    func testInheritProtocolMembersPrefersDefaultModuleProtocol() {
        let parser = Parser()
        parser.defaultModule = "MapKit"
        let geoMod = TypeNode(name: "GeoServices")
        geoMod.kind = "module"
        let geoItem = TypeNode(name: "MapItem")
        geoItem.kind = "unknown"
        geoMod.nestedTypes["MapItem"] = geoItem
        parser.modules["GeoServices"] = geoMod

        let mkMod = TypeNode(name: "MapKit")
        mkMod.kind = "module"
        let mkItem = TypeNode(name: "MapItem")
        mkItem.kind = "protocol"
        mkItem.members["name"] = .property(name: "name", type: "String", isReadOnly: true, isStatic: false)
        mkMod.nestedTypes["MapItem"] = mkItem

        let addrItem = TypeNode(name: "MapAddressItem")
        addrItem.kind = "struct"
        addrItem.conformances = ["MapKit.MapItem"]
        mkMod.nestedTypes["MapAddressItem"] = addrItem
        parser.modules["MapKit"] = mkMod

        parser.applyTypeFixups()
        XCTAssertNotNil(addrItem.members["name"])
    }

    func testTransferRepresentationAndViewRepresentableBodySynthesis() {
        let parser = Parser()
        parser.defaultModule = "CoreTransferable"
        let rep = TypeNode(name: "DataRepresentation")
        rep.kind = "struct"
        rep.isGeneric = true
        rep.conformances = ["TransferRepresentation"]
        rep.members["body"] = .property(name: "body", type: "A.Body", isReadOnly: true, isStatic: false)
        let repCode = rep.generateCode(indent: "", parser: parser)
        XCTAssertTrue(repCode.contains("public var body: Never"))

        let viewRep = TypeNode(name: "CustomPicker")
        viewRep.kind = "struct"
        viewRep.conformances = ["SwiftUI.NSViewRepresentable", "SwiftUI.View"]
        let viewRepCode = viewRep.generateCode(indent: "", parser: parser)
        XCTAssertFalse(viewRepCode.contains("public typealias Body = SwiftUI.EmptyView"))
        XCTAssertFalse(viewRepCode.contains("public var body: SwiftUI.EmptyView"))
    }

    func testExtensionMethodGenericShadowingNotRenamedByTrailingBlanketPass() {
        let parser = Parser()
        parser.defaultModule = "_AppIntents_SwiftUI"
        let extNode = TypeNode(name: "Array")
        extNode.kind = "struct"
        extNode.isGeneric = true
        extNode.extensionMembers["foo"] = .method(name: "foo", signature: "foo<A>(value: A) -> A", isStatic: false)
        let out = extNode.generateExtensions(defaultModule: "_AppIntents_SwiftUI", parser: parser, path: "Swift")
        XCTAssertTrue(out.contains("func foo<A>(value: A) -> A"))
        XCTAssertFalse(out.contains("func foo<Element>(value: Element)"))
    }

    func testDefaultReturnValueOpaqueSendableCollections() {
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "[Swift.String : some Sendable]"), "[:] as [Swift.String : Int]")
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "[some Sendable]"), "[] as [Int]")
    }

    func testSyntaxCleanupsForSendableMethodNameAndProtocolCompositionMetatype() {
        let raw = """
        public protocol _Cap {
            func accept@Sendable(connection: NSXPCConnection) -> Bool
        }
        public class CKSessionID {
            public init(wrappedType: Decodable & Encodable & Hashable.Type) { fatalError() }
        }
        """
        let cleaned = SwiftInterfaceGen.applyGenericSyntaxCleanupPassOne(raw)
        XCTAssertTrue(cleaned.contains("func accept(connection: NSXPCConnection) -> Bool"))
        XCTAssertTrue(cleaned.contains("(Decodable & Encodable & Hashable).Type"))
    }

    func testSelfNamedObjectiveCBridgeableStructUsesAnyObject() {
        let parser = Parser()
        parser.defaultModule = "PencilKit"
        let drawing = TypeNode(name: "PKDrawing")
        drawing.kind = "struct"
        drawing.conformances = ["_ObjectiveCBridgeable"]
        drawing.members["_bridgeToObjectiveC"] = .method(name: "_bridgeToObjectiveC", signature: "_bridgeToObjectiveC() -> PKDrawing", isStatic: false)
        drawing.members["_unconditionallyBridgeFromObjectiveC"] = .method(name: "_unconditionallyBridgeFromObjectiveC", signature: "_unconditionallyBridgeFromObjectiveC(_ arg1: PKDrawing?) -> PKDrawing", isStatic: true)
        let code = drawing.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public func _bridgeToObjectiveC() -> AnyObject"))
        XCTAssertTrue(code.contains("public static func _unconditionallyBridgeFromObjectiveC(_ arg1: AnyObject?) -> PKDrawing"))
    }

    func testConstrainedAssociatedTypeSynthesis() {
        let parser = Parser()
        parser.defaultModule = "TelephonyMessagingKit"
        let mod = TypeNode(name: "TelephonyMessagingKit")
        mod.kind = "module"
        parser.modules["TelephonyMessagingKit"] = mod

        let msgIDProto = TypeNode(name: "XPCMessageID")
        msgIDProto.kind = "protocol"
        mod.nestedTypes["XPCMessageID"] = msgIDProto

        let smsServer = TypeNode(name: "SMSServer")
        smsServer.kind = "struct"
        let nestedMsgID = TypeNode(name: "MessageID")
        nestedMsgID.kind = "enum"
        nestedMsgID.conformances = ["XPCMessageID"]
        smsServer.nestedTypes["MessageID"] = nestedMsgID
        mod.nestedTypes["SMSServer"] = smsServer

        let xpcMsgProto = TypeNode(name: "XPCMessage")
        xpcMsgProto.kind = "protocol"
        xpcMsgProto.members["associatedtype Failure"] = .associatedType("associatedtype Failure: Swift.Error")
        xpcMsgProto.members["associatedtype Reply"] = .associatedType("associatedtype Reply: Decodable")
        xpcMsgProto.members["associatedtype MessageID"] = .associatedType("associatedtype MessageID: XPCMessageID")
        mod.nestedTypes["XPCMessage"] = xpcMsgProto

        let req = TypeNode(name: "CarrierRequest")
        req.kind = "struct"
        req.conformances = ["XPCMessage"]
        mod.nestedTypes["CarrierRequest"] = req

        let code = req.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public typealias Failure = Swift.Never"))
        XCTAssertTrue(code.contains("public typealias Reply = Swift.Int"))
        XCTAssertTrue(code.contains("public typealias MessageID = SMSServer.MessageID"))
    }

    func testResultExtensionRenameAndThrowsAnyCleanup() {
        let parser = Parser()
        parser.defaultModule = "SensitiveContentAnalysis"
        let resNode = TypeNode(name: "Result")
        resNode.kind = "enum"
        resNode.isGeneric = true
        resNode.constrainedExtensions["where A == ()"] = [
            "init": .initializer("init(failure: B?)")
        ]
        let extOut = resNode.generateExtensions(defaultModule: "SensitiveContentAnalysis", parser: parser, path: "Swift")
        XCTAssertTrue(extOut.contains("where Success == ()"))
        XCTAssertTrue(extOut.contains("init(failure: Failure?)"))

        let cleaned = SwiftInterfaceGen.applyGenericSyntaxCleanupPassOne("public init(catching: () throws (Any) -> Any)")
        XCTAssertTrue(cleaned.contains("throws (any Swift.Error)"))
    }

    func testSubscriptStripsBorrowingAndConsuming() {
        let parser = Parser()
        parser.defaultModule = "CoreVideo"
        let s = TypeNode(name: "CVPixelBufferCreationAttributes")
        s.kind = "struct"
        s.members["subscript"] = .property(name: "subscript", type: "(borrowing WritableKeyPath<Int, String>, consuming Int) -> String?", isReadOnly: true, isStatic: false)
        let code = s.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public subscript"))
        XCTAssertFalse(code.contains("borrowing WritableKeyPath"))
        XCTAssertFalse(code.contains("consuming Int"))
    }

    func testDisambiguateDuplicateParameterNames() {
        let sig = "swapBucketValues<GenericA>(for: GenericA, withCurrentValue: Swift.Int, and: GenericA, withCurrentValue: Swift.Int) -> ()"
        let out = TypeNode.disambiguateDuplicateParameterNames(in: sig)
        XCTAssertEqual(out, "swapBucketValues<GenericA>(for: GenericA, withCurrentValue: Swift.Int, and: GenericA, withCurrentValue _p3: Swift.Int) -> ()")

        let uniqueSig = "foo(a: Int, b _b: Int) -> ()"
        XCTAssertEqual(TypeNode.disambiguateDuplicateParameterNames(in: uniqueSig), uniqueSig)
    }

    func testDeduplicateIdenticalMemberLinesInSameBlock() {
        let code = """
        public class A {
            public final func handle(_ x: Int) -> () {}
            public final func handle(_ x: Int) -> () {}
            public final func handle(_ x: String) -> () {}
        }
        public class B {
            public final func handle(_ x: Int) -> () {}
        }
        """
        let out = SwiftInterfaceGen.deduplicateIdenticalMemberLines(code)
        XCTAssertEqual(out.components(separatedBy: "handle(_ x: Int)").count - 1, 2)
        XCTAssertEqual(out.components(separatedBy: "handle(_ x: String)").count - 1, 1)
    }

    func testResolvePersistentModelBackingDataTypes() {
        let constrained = """
        public class SensitiveHandle: SwiftData.PersistentModel {
            required public init(backingData: any SwiftData.BackingData<Self.Model == SensitiveHandle>) { fatalError() }
        }
        """
        let beforeOut = SwiftInterfaceGen.resolvePersistentModelBackingDataTypes(
            constrained, defaultModule: "SensitiveContentAnalysis", beforeStrip: true
        )
        XCTAssertTrue(beforeOut.contains("any SwiftData.BackingData<SensitiveHandle>"))

        let bare = """
        @_fixed_layout public class SensitiveHandle: SwiftData.PersistentModel {
            required public init(backingData: any SwiftData.BackingData) { fatalError() }
            public final var persistentBackingData: any SwiftData.BackingData { get { fatalError() } set {} }
        }
        """
        let afterOut = SwiftInterfaceGen.resolvePersistentModelBackingDataTypes(
            bare, defaultModule: "SensitiveContentAnalysis", beforeStrip: false
        )
        XCTAssertTrue(afterOut.contains("backingData: any SwiftData.BackingData<SensitiveHandle>"))
        XCTAssertTrue(afterOut.contains("persistentBackingData: any SwiftData.BackingData<SensitiveHandle>"))
    }

    func testProtocolWithNonCopyableConstrainedExtensionEmitsNonCopyable() {
        let parser = Parser()
        parser.defaultModule = "CoreVideo"
        let proto = TypeNode(name: "CVBufferRepresentable")
        proto.kind = "protocol"
        proto.constrainedExtensions["where A: ~Swift.Copyable"] = [
            "unsafeBuffer": .property(name: "unsafeBuffer", type: "Self.Buffer", isReadOnly: true, isStatic: false)
        ]
        let code = proto.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("public protocol CVBufferRepresentable: ~Copyable {"))
    }

    func testInheritProtocolMembersMatchesGenericBaseName() {
        let parser = Parser()
        parser.defaultModule = "CoreVideo"
        let mod = TypeNode(name: "CoreVideo")
        mod.kind = "module"
        parser.modules["CoreVideo"] = mod

        let proto = TypeNode(name: "CVBufferRepresentable")
        proto.kind = "protocol"
        proto.members["associatedtype Buffer"] = .associatedType("associatedtype Buffer")
        proto.members["func withUnsafeBuffer<A1>(_: (Self.Buffer) throws -> A1) throws -> A1"] = .method(
            name: "withUnsafeBuffer<A1>",
            signature: "withUnsafeBuffer<A1>(_ arg1: (Self.Buffer) throws -> A1) throws -> A1",
            isStatic: false
        )
        mod.nestedTypes["CVBufferRepresentable"] = proto

        let s = TypeNode(name: "CVMutablePixelBuffer")
        s.kind = "struct"
        s.conformances = ["CVBufferRepresentable"]
        s.members["func withUnsafeBuffer<A>(_: (CVBuffer) throws -> A) throws -> A"] = .method(
            name: "withUnsafeBuffer<A>",
            signature: "withUnsafeBuffer<A>(_ arg1: (CVBuffer) throws -> A) throws -> A",
            isStatic: false
        )
        mod.nestedTypes["CVMutablePixelBuffer"] = s

        parser.applyTypeFixups()

        let synthesized = s.members.values.filter {
            if case .method(let name, let sig, _) = $0 {
                return name.hasPrefix("withUnsafeBuffer") && sig.contains("(Any)")
            }
            return false
        }
        XCTAssertTrue(synthesized.isEmpty)
    }

    func testDeduplicateFallbackTypealiasesKeepsFirstNonFallback() {
        let code = """
        public class EndpointDetector {
            public typealias Result = ModuleOutput
            public typealias Other = Any
            public typealias Other = RealOther
            public typealias Result = CommandRecognizer.Result
        }
        """
        let out = SwiftInterfaceGen.deduplicateFallbackTypealiases(code)
        XCTAssertTrue(out.contains("public typealias Result = ModuleOutput"))
        XCTAssertFalse(out.contains("public typealias Result = CommandRecognizer.Result"))
        XCTAssertTrue(out.contains("public typealias Other = RealOther"))
        XCTAssertFalse(out.contains("public typealias Other = Any"))
    }

    func testChainedAssociatedTypeInScopePreserved() {
        let sig = "fitted(to: GenericA) -> A.Transformer.Input"
        let out = sig.replaceGenericPlaceholderPathsWithAny(inScope: ["A", "GenericA", "Transformer"])
        XCTAssertEqual(out, "fitted(to: GenericA) -> A.Transformer.Input")

        let proto = TypeNode(name: "SupervisedEstimator")
        proto.kind = "protocol"
        proto.members["associatedtype Transformer"] = .associatedType("associatedtype Transformer")
        proto.members["fitted"] = .method(name: "fitted", signature: "fitted() -> A.Transformer.Input", isStatic: false)
        let protoCode = proto.generateCode(indent: "", parser: Parser())
        XCTAssertTrue(protoCode.contains("Self.Transformer.Input"))
    }

    func testUnsafeBufferPointerExtensionPlaceholderRename() {
        let parser = Parser()
        parser.defaultModule = "MusicUnderstanding"
        let ubp = TypeNode(name: "UnsafeBufferPointer")
        ubp.isGeneric = true
        ubp.constrainedExtensions["where A: Equatable"] = [
            "_firstIndex": .method(name: "_firstIndex", signature: "_firstIndex(of: A) -> Swift.Int?", isStatic: false)
        ]
        let extOut = ubp.generateExtensions(defaultModule: "MusicUnderstanding", parser: parser, path: "Swift")
        XCTAssertTrue(extOut.contains("where Element: Equatable"))
        XCTAssertTrue(extOut.contains("_firstIndex(of: Element)"))
    }

    func testClosedRangeInferredComparableBoundAndParameterPackEach() {
        let parser = Parser()
        parser.defaultModule = "TestMod"
        let bounded = TypeNode(name: "BoundedRange")
        bounded.kind = "struct"
        bounded.isGeneric = true
        bounded.members["bounds"] = .property(name: "bounds", type: "ClosedRange<A>", isReadOnly: true, isStatic: false)
        let boundedCode = bounded.generateCode(indent: "", parser: parser)
        XCTAssertTrue(boundedCode.contains("public struct BoundedRange<A: Swift.Comparable>"))

        let tuple = TypeNode(name: "TuplePack")
        tuple.kind = "struct"
        tuple.isGeneric = true
        tuple.conformances = ["Hashable"]
        tuple.members["init"] = .initializer("init(_ arg1: repeat A)")
        tuple.members["elements"] = .property(name: "elements", type: "(repeat A)", isReadOnly: false, isStatic: false)
        let tupleCode = tuple.generateCode(indent: "", parser: parser)
        XCTAssertTrue(tupleCode.contains("public struct TuplePack<each A>"))
        XCTAssertTrue(tupleCode.contains("TuplePack<repeat each A>"))
        XCTAssertTrue(tupleCode.contains("var elements: (repeat each A) { get { fatalError() } }"))

        tuple.constrainedExtensions["where A: Hashable"] = [
            "_make": .method(name: "_make", signature: "_make(_ arg1: OtherNonVariadic<TuplePack<Pack{repeat A}>, Pack{repeat A}>) -> Swift.Int", isStatic: true)
        ]
        let tupleExt = tuple.generateExtensions(defaultModule: "TestMod", parser: parser, path: "")
        XCTAssertTrue(tupleExt.contains("TuplePack<repeat each A>, Pack{repeat"))

        let nonPack = TypeNode(name: "Connection")
        nonPack.kind = "struct"
        nonPack.isGeneric = true
        nonPack.members["init"] = .initializer("init<A1>(_ x: (A, repeat each A1))")
        let nonPackCode = nonPack.generateCode(indent: "", parser: parser)
        XCTAssertTrue(nonPackCode.contains("public struct Connection<A>"))
        XCTAssertFalse(nonPackCode.contains("each A>"))
    }

    func testSynthesizeUndeclaredSPITypeStubsSkipsImportedModules() {
        let parser = Parser()
        parser.referencedModules.insert("_AuthenticationServices_SwiftUI")
        let code = """
        public struct Foo {
            public init(_ x: _AuthenticationServices_SwiftUI.WebAuthenticationSession, _ y: _PrivateSPI) {}
        }
        """
        let out = SwiftInterfaceGen.synthesizeUndeclaredSPITypeStubs(code, parser: parser)
        XCTAssertFalse(out.contains("public struct _AuthenticationServices_SwiftUI"))
        XCTAssertTrue(out.contains("public struct _PrivateSPI"))
    }

    func testBatch12DiscriminatorVoidClosureCatalogAssetAndNSManagedObjectOverrides() {
        XCTAssertEqual(
            SwiftInterfaceGen.stripPrivateDiscriminators("GroupSessionTable.(Storage in _64E0A582F9EAD21ED97E5C2A)"),
            "GroupSessionTable.Storage"
        )
        XCTAssertEqual(TypeNode.getDefaultValue(for: "(GenericA) -> ()"), "{ _ in }")

        let mkParser = Parser()
        mkParser.defaultModule = "MusicKit"
        let mkCatalog = TypeNode(name: "CatalogAsset")
        mkCatalog.kind = "struct"
        mkCatalog.isGeneric = true
        mkCatalog.members["meta"] = .property(name: "meta", type: "A", isReadOnly: true, isStatic: false)
        mkCatalog.members["contents"] = .property(name: "contents", type: "B", isReadOnly: true, isStatic: false)
        let mkCode = mkCatalog.generateCode(indent: "", parser: mkParser)
        XCTAssertFalse(mkCode.contains("AssetMetadata"))
        XCTAssertTrue(mkCode.contains("public struct CatalogAsset<A>"), "Got: \(mkCode)")

        let fkParser = Parser()
        fkParser.defaultModule = "FinanceKit"
        let mo = TypeNode(name: "ManagedAccountBalance")
        mo.kind = "class"
        mo.baseClass = "NSManagedObject"
        mo.members["willSave"] = .method(name: "willSave", signature: "willSave() -> ()", isStatic: false)
        mo.members["validateForUpdate"] = .method(name: "validateForUpdate", signature: "validateForUpdate() throws -> ()", isStatic: false)
        mo.members["description"] = .property(name: "description", type: "Swift.String", isReadOnly: true, isStatic: false)
        let moCode = mo.generateCode(indent: "", parser: fkParser)
        XCTAssertTrue(moCode.contains("public override func willSave()"))
        XCTAssertTrue(moCode.contains("public override func validateForUpdate()"))
        XCTAssertTrue(moCode.contains("public override var description:"))
    }

    func testBatch12Round2FormatStyleWhereSelfConcreteWitnessAndSubjectError() {
        let fkParser = Parser()
        fkParser.defaultModule = "FinanceKit"
        let fmt = TypeNode(name: "SingleDateFormatter")
        fmt.kind = "struct"
        fmt.conformances = ["Foundation.FormatStyle"]
        fmt.members["format"] = .method(name: "format", signature: "format(_ arg1: Date, now: Date) -> Swift.String", isStatic: false)
        let fmtCode = fmt.generateCode(indent: "", parser: fkParser)
        XCTAssertTrue(fmtCode.contains("public func format(_ value: Date) -> Swift.String { fatalError() }"))

        let mkParser = Parser()
        mkParser.defaultModule = "MusicKit"
        let proto = TypeNode(name: "VisualIdenticality")
        proto.kind = "protocol"
        proto.members["isEqual"] = .method(name: "isApproximatelyEqual", signature: "isApproximatelyEqual<GenericA>(to: GenericA) -> Swift.Bool where GenericA: Self", isStatic: false)
        proto.members["combine"] = .method(name: "combine", signature: "combine<A1>(_ arg1: Self, _ arg2: A1) -> Swift.Bool where A1: DataProtocol", isStatic: true)
        let protoCode = proto.generateCode(indent: "", parser: mkParser)
        XCTAssertTrue(protoCode.contains("where GenericA: VisualIdenticality"), "Got: \(protoCode)")
        XCTAssertTrue(protoCode.contains("_ arg1: Self, _ arg2: GenericA"), "Got: \(protoCode)")

        let mod = TypeNode(name: "MusicKit")
        let convProto = TypeNode(name: "CloudResourceConvertible")
        convProto.kind = "protocol"
        convProto.members["associatedtype CloudMusicItemType"] = .associatedType("associatedtype CloudMusicItemType: CloudMusicItem")
        convProto.members["init"] = .initializer("init<A1>(_ arg1: CloudResource<Self.CloudMusicItemType>, configuration: A1)")
        mod.nestedTypes["CloudResourceConvertible"] = convProto
        let dummy = TypeNode(name: "TopResult")
        dummy.kind = "enum"
        dummy.conformances = ["CloudMusicItem"]
        mod.nestedTypes["TopResult"] = dummy
        let curator = TypeNode(name: "Curator")
        curator.kind = "struct"
        curator.conformances = ["CloudResourceConvertible"]
        curator.members["init"] = .initializer("init<A>(_ arg1: CloudResource<CloudCurator>, configuration: A)")
        mod.nestedTypes["Curator"] = curator
        mkParser.modules["MusicKit"] = mod
        let curatorCode = curator.generateCode(indent: "", parser: mkParser)
        XCTAssertFalse(curatorCode.contains("public typealias CloudMusicItemType = TopResult"))

        let gaParser = Parser()
        gaParser.defaultModule = "GroupActivities"
        gaParser.discoveredGenerics["GroupActivities.Subject"] = 2
        let subj = TypeNode(name: "Subject")
        subj.kind = "struct"
        subj.isGeneric = true
        subj.members["init"] = .initializer("init(_ a: A, _ b: B)")
        subj.members["projectedValue"] = .property(name: "projectedValue", type: "PassthroughSubject<A, B>", isReadOnly: true, isStatic: false)
        let subjCode = subj.generateCode(indent: "", parser: gaParser)
        XCTAssertTrue(subjCode.contains("B: Error"), "Got: \(subjCode)")

        let selfFmt = TypeNode(name: "DeliveryDateFormatter")
        selfFmt.kind = "struct"
        selfFmt.conformances = ["Foundation.FormatStyle"]
        selfFmt.members["format"] = .method(name: "format", signature: "format(_ arg1: DeliveryDateFormatter.FormatInput, now: Date) -> DeliveryDateFormatter.FormatOutput", isStatic: false)
        let selfFmtCode = selfFmt.generateCode(indent: "", parser: fkParser)
        XCTAssertTrue(selfFmtCode.contains("public typealias FormatInput = Date"))
        XCTAssertTrue(selfFmtCode.contains("public typealias FormatOutput = Swift.String"))
        XCTAssertTrue(selfFmtCode.contains("public func format(_ value: Date) -> Swift.String { fatalError() }"))

        let actorMod = TypeNode(name: "FinanceKit")
        let descEnum = TypeNode(name: "TaskQueueDescriptor")
        descEnum.kind = "enum"
        descEnum.members["consent"] = .enumCase(name: "consent", payload: "Swift.String", hasLabel: false)
        actorMod.nestedTypes["TaskQueueDescriptor"] = descEnum
        let actorProto = TypeNode(name: "BankConnectTaskQueueProviding")
        actorProto.kind = "protocol"
        actorProto.members["taskQueue"] = .method(name: "taskQueue", signature: "taskQueue(for: TaskQueueDescriptor) async -> Swift.Int", isStatic: false)
        actorMod.nestedTypes["BankConnectTaskQueueProviding"] = actorProto
        let actorClass = TypeNode(name: "BankConnectTaskQueueProvider")
        actorClass.kind = "class"
        actorClass.conformances = ["Actor", "BankConnectTaskQueueProviding"]
        actorMod.nestedTypes["BankConnectTaskQueueProvider"] = actorClass
        fkParser.modules["FinanceKit"] = actorMod
        let descCode = descEnum.generateCode(indent: "", parser: fkParser)
        XCTAssertTrue(descCode.contains("@unchecked Sendable"))
    }

    func testBatch13OptionSetRawValueDoubleUnderscoreStubAndSyncProtocolProp() {
        let parser = Parser()
        parser.defaultModule = "RealityKit"
        let opts = TypeNode(name: "__StatisticsOptions")
        opts.kind = "struct"
        opts.conformances = ["OptionSet", "RawRepresentable"]
        opts.members["rawValue"] = .property(name: "rawValue", type: "UInt32", isReadOnly: true, isStatic: false)
        let optsCode = opts.generateCode(indent: "", parser: parser)
        XCTAssertTrue(optsCode.contains("public init(rawValue: UInt32) { fatalError() }"))

        let stubOut = SwiftInterfaceGen.synthesizeUndeclaredSPITypeStubs("""
        public enum MaterialColorParameter: _ExpressibleByColorLiteral {
            public static var ref: __ComponentTypeRef { get { fatalError() } }
        }
        """)
        XCTAssertFalse(stubOut.contains("struct _ExpressibleByColorLiteral"))
        XCTAssertTrue(stubOut.contains("public struct __ComponentTypeRef"))

        let gaParser = Parser()
        gaParser.defaultModule = "GroupActivities"
        let mod = TypeNode(name: "GroupActivities")
        let gp = TypeNode(name: "GroupActivity")
        gp.kind = "protocol"
        gp.asyncGetterMembers.insert("metadata")
        gp.members["metadata"] = .property(name: "metadata", type: "Swift.String", isReadOnly: true, isStatic: false)
        mod.nestedTypes["GroupActivity"] = gp
        let act = TypeNode(name: "AnyGroupActivity")
        act.kind = "struct"
        act.conformances = ["GroupActivity"]
        act.asyncGetterMembers.insert("metadata")
        act.members["metadata"] = .property(name: "metadata", type: "Swift.String", isReadOnly: true, isStatic: false)
        mod.nestedTypes["AnyGroupActivity"] = act
        gaParser.modules["GroupActivities"] = mod
        let actCode = act.generateCode(indent: "", parser: gaParser)
        XCTAssertFalse(actCode.contains("get async"))

        let table = TypeNode(name: "GroupSessionTable")
        table.kind = "class"
        table.parent = mod
        table.members["contents"] = .property(name: "contents", type: "[UUID : GroupSessionTable.(Storage in _64E0A582F9EAD21ED97E5C2A)]", isReadOnly: false, isStatic: false)
        let tableCode = table.generateCode(indent: "", parser: gaParser)
        XCTAssertTrue(tableCode.contains("public struct Storage: Codable, Hashable, @unchecked Sendable {}"))
    }

    func testBatch13QualifiedRetroactiveOverloadAndSwiftActorSendable() {
        let parser = Parser()
        parser.defaultModule = "TestMod"
        let mod = TypeNode(name: "TestMod")

        // 1. Module-qualified retroactive protocol with overloaded methods
        let proto = TypeNode(name: "AssetManager")
        proto.kind = "protocol"
        proto.members["process1"] = .method(name: "process", signature: "process(request: Swift.Int) async throws -> Swift.String", isStatic: false)
        proto.members["process2"] = .method(name: "process", signature: "process(request: Swift.Int) async throws -> any Swift.Error", isStatic: false)
        mod.nestedTypes["AssetManager"] = proto

        let extMod = TypeNode(name: "ExtMod")
        let extType = TypeNode(name: "AssetManager")
        extType.kind = "struct"
        extType.parent = extMod
        extType.conformances = ["TestMod.AssetManager"]
        extType.extensionMembers["process2"] = .method(name: "process", signature: "process(request: Swift.Int) async throws -> any Error", isStatic: false)
        extMod.nestedTypes["AssetManager"] = extType

        parser.modules["TestMod"] = mod
        parser.modules["ExtMod"] = extMod
        let extCode = extType.generateExtensions(defaultModule: "TestMod", parser: parser, path: "ExtMod")
        XCTAssertTrue(extCode.contains("extension ExtMod.AssetManager: TestMod.AssetManager"))
        XCTAssertTrue(extCode.contains("public func process(request: Swift.Int) async throws -> Swift.String { fatalError() }"))
        // Existing overload must not be duplicated
        let errMatches = extCode.components(separatedBy: "-> any Error").count - 1
        XCTAssertEqual(errMatches, 1)

        // 2. Protocol & class referenced by an actor whose conformances still contain "Swift.Actor"
        let alphaProto = TypeNode(name: "AlphaProto")
        alphaProto.kind = "protocol"
        mod.nestedTypes["AlphaProto"] = alphaProto

        let alphaImpl = TypeNode(name: "AlphaImpl")
        alphaImpl.kind = "class"
        alphaImpl.conformances = ["AlphaProto"]
        mod.nestedTypes["AlphaImpl"] = alphaImpl

        let providerProto = TypeNode(name: "ProviderProto")
        providerProto.kind = "protocol"
        providerProto.members["alpha"] = .property(name: "alpha", type: "any AlphaProto", isReadOnly: true, isStatic: false)
        mod.nestedTypes["ProviderProto"] = providerProto

        let betaActor = TypeNode(name: "BetaActor")
        betaActor.kind = "class"
        betaActor.conformances = ["Swift.Actor", "ProviderProto"]
        mod.nestedTypes["BetaActor"] = betaActor

        let alphaProtoCode = alphaProto.generateCode(indent: "", parser: parser)
        XCTAssertTrue(alphaProtoCode.contains("public protocol AlphaProto: Sendable"))
        let alphaImplCode = alphaImpl.generateCode(indent: "", parser: parser)
        XCTAssertTrue(alphaImplCode.contains("@unchecked Sendable"))

        // 3. NSObject + NSCoding subclass with storedMembers uses fatalError() in override init() & init?(coder:)
        let spatial = TypeNode(name: "_SpatialTemplatePreference")
        spatial.kind = "class"
        spatial.baseClass = "NSObject"
        spatial.conformances = ["NSCoding"]
        spatial.storedMembers.insert("contentExtent")
        spatial.members["contentExtent"] = .property(name: "contentExtent", type: "CGFloat?", isReadOnly: true, isStatic: false)
        spatial.members["init"] = .initializer("init()")
        let spatialCode = spatial.generateCode(indent: "", parser: parser)
        XCTAssertTrue(spatialCode.contains("override init() { fatalError() }"))
        XCTAssertTrue(spatialCode.contains("public required init?(coder: NSCoder) { fatalError() }"))

        // 4. Non-private-discriminator refs (Prompt.Any / Request.Result) must not synthesize nested structs
        let prompt = TypeNode(name: "Prompt")
        prompt.kind = "struct"
        prompt.parent = mod
        prompt.members["weird"] = .property(name: "weird", type: "Prompt.Any", isReadOnly: true, isStatic: false)
        prompt.members["res"] = .property(name: "res", type: "Prompt.Result", isReadOnly: true, isStatic: false)
        let promptCode = prompt.generateCode(indent: "", parser: parser)
        XCTAssertFalse(promptCode.contains("public struct Any"))
        XCTAssertFalse(promptCode.contains("public struct Result"))

        // 5. Retroactive conformance on Swift.Never does not duplicate method using Never vs A
        let layoutProto = TypeNode(name: "_LayoutProto")
        layoutProto.kind = "protocol"
        layoutProto.members["layout"] = .method(name: "_layout", signature: "_layout(_ arg1: A, _ arg2: Swift.Int) -> ()", isStatic: true)
        mod.nestedTypes["_LayoutProto"] = layoutProto

        let swiftMod = TypeNode(name: "Swift")
        let neverExt = TypeNode(name: "Never")
        neverExt.kind = "enum"
        neverExt.parent = swiftMod
        neverExt.conformances = ["_LayoutProto"]
        neverExt.extensionMembers["layout"] = .method(name: "_layout", signature: "_layout(_ arg1: Never, _ arg2: Swift.Int) -> ()", isStatic: true)
        swiftMod.nestedTypes["Never"] = neverExt
        parser.modules["Swift"] = swiftMod
        let neverExtCode = neverExt.generateExtensions(defaultModule: "TestMod", parser: parser, path: "Swift")
        let layoutCount = neverExtCode.components(separatedBy: "func _layout(").count - 1
        XCTAssertEqual(layoutCount, 1)

        // 6. Module-qualified return type matching protocol Self (ExtMod.AssetManager vs Self) must not duplicate
        proto.members["make"] = .method(name: "make", signature: "make() -> A", isStatic: true)
        extType.extensionMembers["make"] = .method(name: "make", signature: "make() -> ExtMod.AssetManager", isStatic: true)
        let extCodeQualifiedSelf = extType.generateExtensions(defaultModule: "TestMod", parser: parser, path: "ExtMod")
        XCTAssertEqual(extCodeQualifiedSelf.components(separatedBy: "func make()").count - 1, 1)
    }

    func testBatch14RemovingUnusedGenericPreservesBodyAndEmptyObjcExtSkipped() {
        let sig = "public func instancePrefix<A>(for: A) -> Swift.String where A: ~Copyable { fatalError() }"
        let pruned = sig.removingUnusedMethodGenericParams()
        XCTAssertEqual(pruned, "public func instancePrefix<A>(for: A) -> Swift.String { fatalError() }")

        let parser = Parser()
        parser.defaultModule = "CoreGraphics"
        let cMod = TypeNode(name: "__C")
        let emptyObjC = TypeNode(name: "CGBitmapFormat")
        emptyObjC.kind = "class"
        emptyObjC.parent = cMod
        cMod.nestedTypes["CGBitmapFormat"] = emptyObjC
        parser.modules["__C"] = cMod
        XCTAssertEqual(emptyObjC.generateExtensions(defaultModule: "CoreGraphics", parser: parser, path: ""), "")

        let emptyBridged = TypeNode(name: "CGBitmapFormat")
        emptyBridged.kind = "class"
        emptyBridged.isObjcBridged = true
        XCTAssertEqual(emptyBridged.generateCode(indent: "", parser: parser), "")

        let bridgeProto = TypeNode(name: "_CustomBridgeable")
        bridgeProto.kind = "protocol"
        bridgeProto.conformances = ["_ObjectiveCBridgeable"]
        XCTAssertTrue(bridgeProto.getAllAssociatedTypes(parser: parser).contains("_ObjectiveCType"))

        let setAlg = TypeNode(name: "UnorderedView")
        setAlg.kind = "struct"
        setAlg.conformances = ["SetAlgebra"]
        setAlg.members["insert"] = .method(name: "insert", signature: "insert(_ arg1: Swift.Int) -> (inserted: Swift.Bool, memberAfterInsert: Swift.Int)", isStatic: false)
        setAlg.members["intersection"] = .method(name: "intersection", signature: "intersection(_ arg1: UnorderedView) -> UnorderedView", isStatic: false)
        let setAlgCode = setAlg.generateCode(indent: "", parser: parser)
        XCTAssertEqual(setAlgCode.components(separatedBy: "func intersection(").count - 1, 1)
    }

    func testBatch15USDKitProtocolWitnessesAndAmbiguousLiterals() {
        let parser = Parser()
        parser.defaultModule = "USDKit"
        let mod = TypeNode(name: "USDKit")

        // 1. Generic protocol with existing associatedtype T must not emit bogus associatedtype A
        let sdfListProxy = TypeNode(name: "SdfListProxy")
        sdfListProxy.kind = "protocol"
        sdfListProxy.isGeneric = true
        sdfListProxy.members["T"] = .associatedType("associatedtype T")
        mod.nestedTypes["SdfListProxy"] = sdfListProxy
        parser.modules["USDKit"] = mod
        let proxyCode = sdfListProxy.generateCode(indent: "", parser: parser)
        XCTAssertFalse(proxyCode.contains("associatedtype A"))
        XCTAssertTrue(proxyCode.contains("associatedtype T"))

        // 2. Dotted nested protocol witness resolution
        let layer = TypeNode(name: "USDLayer")
        layer.kind = "struct"
        let storageProto = TypeNode(name: "_ListOperationStorage")
        storageProto.kind = "protocol"
        let elemProto = TypeNode(name: "_ListOperationElement")
        elemProto.kind = "protocol"
        elemProto.members["_Storage"] = .associatedType("associatedtype _Storage: USDLayer._ListOperationStorage")
        let storageImpl = TypeNode(name: "_TokenStorage")
        storageImpl.kind = "struct"
        storageImpl.conformances = ["any USDKit.USDLayer._ListOperationStorage"]
        layer.nestedTypes["_ListOperationStorage"] = storageProto
        layer.nestedTypes["_ListOperationElement"] = elemProto
        layer.nestedTypes["_TokenStorage"] = storageImpl
        mod.nestedTypes["USDLayer"] = layer

        let tok = TypeNode(name: "USDToken")
        tok.kind = "struct"
        tok.conformances = ["USDLayer._ListOperationElement"]
        mod.nestedTypes["USDToken"] = tok
        let tokCode = tok.generateCode(indent: "", parser: parser)
        XCTAssertTrue(tokCode.contains("public typealias _Storage = USDLayer._TokenStorage"))

        // 3. Ambiguous float/array/stride/SIMDScalar
        let half = TypeNode(name: "GfHalf")
        half.kind = "struct"
        half.conformances = ["ExpressibleByFloatLiteral", "Strideable", "SIMDScalar"]
        half.members["init1"] = .initializer("init(floatLiteral: Swift.Float)")
        half.members["init2"] = .initializer("init(floatLiteral: Swift.Float16)")
        half.members["d1"] = .method(name: "distance", signature: "distance(to: GfHalf) -> Swift.Float", isStatic: false)
        half.members["d2"] = .method(name: "distance", signature: "distance(to: GfHalf) -> Swift.Float16", isStatic: false)
        let halfCode = half.generateCode(indent: "", parser: parser)
        XCTAssertTrue(halfCode.contains("public typealias FloatLiteralType = Swift.Float"))
        XCTAssertTrue(halfCode.contains("public typealias Stride = Swift.Float"))
        XCTAssertTrue(halfCode.contains("public typealias SIMDMaskScalar = Swift.Int16"))
        XCTAssertTrue(halfCode.contains("public typealias Scalar = GfHalf"))

        let vec = TypeNode(name: "GfVec2h")
        vec.kind = "struct"
        vec.conformances = ["ExpressibleByArrayLiteral"]
        vec.members["i1"] = .initializer("init(arrayLiteral: Swift.Float...)")
        vec.members["i2"] = .initializer("init(arrayLiteral: Swift.Float16...)")
        let vecCode = vec.generateCode(indent: "", parser: parser)
        XCTAssertTrue(vecCode.contains("public typealias ArrayLiteralElement = Swift.Float"))

        // 4. External protocol bound (SwiftUI.View) on retroactive extension must not emit local witness
        let viewCfg = TypeNode(name: "_ViewCfg")
        viewCfg.kind = "protocol"
        viewCfg.members["ViewContent"] = .associatedType("associatedtype ViewContent: SwiftUI.View")
        mod.nestedTypes["_ViewCfg"] = viewCfg
        let host = TypeNode(name: "_ExtHost")
        host.kind = "struct"
        host.conformances = ["SwiftUI.View"]
        mod.nestedTypes["_ExtHost"] = host
        let swiftMod = TypeNode(name: "Swift")
        let neverNode = TypeNode(name: "Never")
        neverNode.kind = "enum"
        neverNode.parent = swiftMod
        neverNode.conformances = ["_ViewCfg"]
        neverNode.extensionMembers["consume"] = .method(name: "consume", signature: "consume() -> ()", isStatic: false)
        swiftMod.nestedTypes["Never"] = neverNode
        parser.modules["Swift"] = swiftMod
        let neverExt = neverNode.generateExtensions(defaultModule: "USDKit", parser: parser, path: "Swift")
        XCTAssertFalse(neverExt.contains("typealias ViewContent = _ExtHost"))
    }

    func testWidgetKitBatch16Fixes() {
        let parser = Parser()
        parser.defaultModule = "WidgetKit"
        parser.discoveredGenerics["WidgetKit.ControlPicker"] = 1
        parser.discoveredGenerics["WidgetKit.Cartesian2ProductCollection"] = 2
        let mod = TypeNode(name: "WidgetKit")

        // 1. H1 placeholder beyond G
        let picker = TypeNode(name: "ControlPicker")
        picker.kind = "struct"
        picker.isGeneric = true
        picker.conformances = ["SwiftUI.WidgetConfiguration"]
        picker.members["foo"] = .method(name: "foo", signature: "foo(value: (A1) -> H1) -> () where H1: SwiftUI.View", isStatic: false)
        picker.members["body"] = .property(name: "body", type: "some SwiftUI.View", isReadOnly: true, isStatic: false)
        mod.nestedTypes["ControlPicker"] = picker
        parser.modules["WidgetKit"] = mod
        let pickerCode = picker.generateCode(indent: "", parser: parser)
        XCTAssertTrue(pickerCode.contains("foo<H1>"), "Unexpected pickerCode:\n\(pickerCode)")
        XCTAssertTrue(pickerCode.contains("public var body: Never"))

        // 2. P.Index generic bound inference -> Swift.Collection
        let prod = TypeNode(name: "Cartesian2ProductCollection")
        prod.kind = "struct"
        prod.isGeneric = true
        prod.conformances = ["Collection"]
        prod.members["init"] = .initializer("init(_ arg1: A, _ arg2: B)")
        prod.members["sub"] = .method(name: "at", signature: "at(_ arg1: (A.Index, B.Index)) -> (A.Element, B.Element)", isStatic: false)
        mod.nestedTypes["Cartesian2ProductCollection"] = prod
        let prodCode = prod.generateCode(indent: "", parser: parser)
        XCTAssertTrue(prodCode.contains("A: Swift.Collection"), "Unexpected prodCode:\n\(prodCode)")
        XCTAssertTrue(prodCode.contains("B: Swift.Collection"), "Unexpected prodCode:\n\(prodCode)")

        // 3. NSObject subclass strips redundant Equatable while keeping Comparable
        let loc = TypeNode(name: "WidgetLocalizations")
        loc.kind = "class"
        loc.baseClass = "NSObject"
        loc.conformances = ["Comparable", "Equatable"]
        loc.members["lt"] = .method(name: "<", signature: "<(_ lhs: WidgetLocalizations, _ rhs: WidgetLocalizations) -> Bool", isStatic: true)
        mod.nestedTypes["WidgetLocalizations"] = loc
        let locCode = loc.generateCode(indent: "", parser: parser)
        XCTAssertTrue(locCode.contains(": NSObject, Comparable"))
        XCTAssertFalse(locCode.contains("Equatable"))

        // 4. Non-NSObject class conforming to Comparable synthesizes ==
        let disp = TypeNode(name: "CHSWidgetDisplayPropertiesCodable")
        disp.kind = "class"
        disp.conformances = ["Comparable"]
        disp.members["lt"] = .method(name: "<", signature: "<(_ lhs: CHSWidgetDisplayPropertiesCodable, _ rhs: CHSWidgetDisplayPropertiesCodable) -> Bool", isStatic: true)
        mod.nestedTypes["CHSWidgetDisplayPropertiesCodable"] = disp
        let dispCode = disp.generateCode(indent: "", parser: parser)
        XCTAssertTrue(dispCode.contains("public static func ==(_ lhs: CHSWidgetDisplayPropertiesCodable, _ rhs: CHSWidgetDisplayPropertiesCodable) -> Bool"))

        // 5. Nonisolated async witness in @MainActor WidgetConfiguration
        let expanding = TypeNode(name: "ActivityPreviewSourceExpanding")
        expanding.kind = "protocol"
        expanding.members["archived"] = .method(name: "archivedViewCollections", signature: "archivedViewCollections() async throws -> [Data]", isStatic: false)
        mod.nestedTypes["ActivityPreviewSourceExpanding"] = expanding

        let actCfg = TypeNode(name: "ActivityConfiguration")
        actCfg.kind = "struct"
        actCfg.isGeneric = true
        actCfg.conformances = ["ActivityPreviewSourceExpanding", "SwiftUI.WidgetConfiguration"]
        actCfg.members["archived"] = .method(name: "archivedViewCollections", signature: "archivedViewCollections() async throws -> [Data]", isStatic: false)
        mod.nestedTypes["ActivityConfiguration"] = actCfg
        let actCode = actCfg.generateCode(indent: "", parser: parser)
        XCTAssertTrue(actCode.contains("nonisolated public func archivedViewCollections() async throws -> [Data]"))
    }

    func testBatch17CreateMLComponentsAndPaperKitFixes() {
        // 1. External unresolvable protocol inherited associatedtype synthesis
        do {
            let parser = Parser()
            parser.defaultModule = "PaperKit"
            let mod = TypeNode(name: "PaperKit")
            let proto = TypeNode(name: "CRDefaultedAttributeStringKey")
            proto.kind = "protocol"
            proto.conformances = ["Coherence.CRAttributeStringKey"]
            proto.members["defaultValue"] = .property(name: "defaultValue", type: "A.Value", isReadOnly: true, isStatic: true)
            proto.members["isParagraphAttribute"] = .property(name: "isParagraphAttribute", type: "Swift.Bool", isReadOnly: true, isStatic: true)
            mod.nestedTypes["CRDefaultedAttributeStringKey"] = proto
            parser.modules["PaperKit"] = mod
            let code = proto.generateCode(indent: "", parser: parser)
            XCTAssertTrue(code.contains("associatedtype Value"), "Unexpected proto code:\n\(code)")
            XCTAssertTrue(code.contains("static var defaultValue: Self.Value { get }"), "Unexpected proto code:\n\(code)")
        }

        // 2. replaceGenericPlaceholderPathsWithAny preserves Feature, OutputSequence, Transformer, Annotation
        XCTAssertEqual(
            "GenericA.Feature == AVAudioPCMBuffer, B.OutputSequence, A.Transformer.Input, B.Annotation"
                .replaceGenericPlaceholderPathsWithAny(inScope: ["GenericA", "A", "B"]),
            "GenericA.Feature == AVAudioPCMBuffer, B.OutputSequence, A.Transformer.Input, B.Annotation"
        )
        XCTAssertEqual(
            TypeNode.getDefaultValue(for: "any OSEligibilityProbing & Swift.Sendable"),
            "_Default_OSEligibilityProbing()"
        )

        // 3. CreateMLComponents generic inference, Set<A?> Hashable, Self.Transformer.Output, and where-clause assoc inference
        do {
            let parser = Parser()
            parser.defaultModule = "CreateMLComponents"
            parser.discoveredGenerics["CreateMLComponents.BoostedTreeClassifier"] = 1
            parser.discoveredGenerics["CreateMLComponents.ComposedTemporalTransformer"] = 2
            parser.discoveredGenerics["CreateMLComponents.EstimatorToSupervisedAdaptor"] = 2
            let mod = TypeNode(name: "CreateMLComponents")

            let seqProto = TypeNode(name: "TemporalSequence")
            seqProto.kind = "protocol"
            seqProto.members["Feature"] = .associatedType("associatedtype Feature")
            mod.nestedTypes["TemporalSequence"] = seqProto

            let transProto = TypeNode(name: "Transformer")
            transProto.kind = "protocol"
            transProto.members["Input"] = .associatedType("associatedtype Input")
            transProto.members["Output"] = .associatedType("associatedtype Output")
            transProto.members["applied"] = .method(name: "applied", signature: "applied(to: Self.Input) async throws -> Self.Output", isStatic: false)
            mod.nestedTypes["Transformer"] = transProto

            let tempTransProto = TypeNode(name: "TemporalTransformer")
            tempTransProto.kind = "protocol"
            tempTransProto.members["Input"] = .associatedType("associatedtype Input")
            tempTransProto.members["Output"] = .associatedType("associatedtype Output")
            tempTransProto.members["OutputSequence"] = .associatedType("associatedtype OutputSequence: TemporalSequence")
            tempTransProto.members["applied"] = .method(name: "applied", signature: "applied<GenericA>(to: GenericA) async throws -> Self.OutputSequence where GenericA: TemporalSequence, Self.Input == GenericA.Feature", isStatic: false)
            tempTransProto.extensionMembers["appending"] = .method(name: "appending<A1>", signature: "appending<A1>(_ arg1: A1) -> ComposedTemporalTransformer<Self, A1> where A1: TemporalTransformer", isStatic: false)
            mod.nestedTypes["TemporalTransformer"] = tempTransProto

            let estProto = TypeNode(name: "Estimator")
            estProto.kind = "protocol"
            estProto.members["Transformer"] = .associatedType("associatedtype Transformer: CreateMLComponents.Transformer")
            estProto.members["encode"] = .method(name: "encode", signature: "encode(_ arg1: A.Transformer) throws -> ()", isStatic: false)
            estProto.constrainedExtensions["where Self.Transformer: Encodable"] = [
                "encode": .method(name: "encode", signature: "encode(_ arg1: A.Transformer) throws -> ()", isStatic: false)
            ]
            estProto.extensionMembers["adaptedAsSupervised"] = .method(name: "adaptedAsSupervised<A1>", signature: "adaptedAsSupervised<A1>(annotationType: A1.Type) -> EstimatorToSupervisedAdaptor<A, A1> where A1: Equatable", isStatic: false)
            mod.nestedTypes["Estimator"] = estProto

            let updEstProto = TypeNode(name: "UpdatableEstimator")
            updEstProto.kind = "protocol"
            updEstProto.conformances = ["Estimator"]
            updEstProto.members["update"] = .method(name: "update", signature: "update(_ arg1: inout A.Transformer, with: A.Transformer.Output) async throws -> ()", isStatic: false)
            mod.nestedTypes["UpdatableEstimator"] = updEstProto

            let supEstProto = TypeNode(name: "SupervisedEstimator")
            supEstProto.kind = "protocol"
            supEstProto.members["Annotation"] = .associatedType("associatedtype Annotation: Equatable")
            supEstProto.members["Transformer"] = .associatedType("associatedtype Transformer: CreateMLComponents.Transformer")
            supEstProto.members["fitted"] = .method(name: "fitted", signature: "fitted<GenericA>(to: GenericA) async throws -> Self.Transformer where GenericA: Swift.Sequence, GenericA.Element == AnnotatedFeature<Self.Transformer.Input, Self.Annotation>", isStatic: false)
            mod.nestedTypes["SupervisedEstimator"] = supEstProto

            // Set<A?> Hashable bound
            let btc = TypeNode(name: "BoostedTreeClassifier")
            btc.kind = "struct"
            btc.isGeneric = true
            btc.members["labels"] = .property(name: "labels", type: "Set<A?>", isReadOnly: false, isStatic: false)
            mod.nestedTypes["BoostedTreeClassifier"] = btc

            // Local protocol extension return type inference (not hijacked by Combine.Subscriber/Publisher)
            let composed = TypeNode(name: "ComposedTemporalTransformer")
            composed.kind = "struct"
            composed.isGeneric = true
            composed.conformances = ["TemporalTransformer"]
            composed.members["applied"] = .method(name: "applied", signature: "applied<GenericA>(to: GenericA) async throws -> B.OutputSequence where GenericA: TemporalSequence, A.Input == GenericA.Feature", isStatic: false)
            mod.nestedTypes["ComposedTemporalTransformer"] = composed

            // where-clause assoc inference (Annotation) + Equatable bound from assocBounds
            let adaptor = TypeNode(name: "EstimatorToSupervisedAdaptor")
            adaptor.kind = "struct"
            adaptor.isGeneric = true
            adaptor.conformances = ["SupervisedEstimator"]
            adaptor.members["fitted"] = .method(name: "fitted", signature: "fitted<GenericA>(to: GenericA) async throws -> A.Transformer where GenericA: Swift.Sequence, GenericA.Element == AnnotatedFeature<A.Transformer.Input, B>", isStatic: false)
            mod.nestedTypes["EstimatorToSupervisedAdaptor"] = adaptor

            // AudioFeaturePrint where-clause Input inference
            let afp = TypeNode(name: "AudioFeaturePrint")
            afp.kind = "struct"
            afp.conformances = ["TemporalTransformer"]
            afp.members["applied"] = .method(name: "applied", signature: "applied<GenericA>(to: GenericA) throws -> AudioFeaturePrint.FeatureSequence where GenericA: TemporalSequence, GenericA.Feature == AVAudioPCMBuffer", isStatic: false)
            mod.nestedTypes["AudioFeaturePrint"] = afp

            parser.modules["CreateMLComponents"] = mod

            let btcCode = btc.generateCode(indent: "", parser: parser)
            XCTAssertTrue(btcCode.contains("A: Swift.Hashable"), "Unexpected btcCode:\n\(btcCode)")

            let composedCode = composed.generateCode(indent: "", parser: parser)
            XCTAssertTrue(composedCode.contains("A: TemporalTransformer"), "Unexpected composedCode:\n\(composedCode)")
            XCTAssertTrue(composedCode.contains("B: TemporalTransformer"), "Unexpected composedCode:\n\(composedCode)")
            XCTAssertFalse(composedCode.contains("Combine.Subscriber"), "Unexpected composedCode:\n\(composedCode)")
            XCTAssertTrue(composedCode.contains("public typealias Input = A.Input"), "Unexpected composedCode:\n\(composedCode)")

            let adaptorCode = adaptor.generateCode(indent: "", parser: parser)
            XCTAssertTrue(adaptorCode.contains("A: Estimator"), "Unexpected adaptorCode:\n\(adaptorCode)")
            XCTAssertTrue(adaptorCode.contains("B: Equatable"), "Unexpected adaptorCode:\n\(adaptorCode)")
            XCTAssertTrue(adaptorCode.contains("public typealias Annotation = B"), "Unexpected adaptorCode:\n\(adaptorCode)")

            let afpCode = afp.generateCode(indent: "", parser: parser)
            XCTAssertTrue(afpCode.contains("public typealias Input = AVAudioPCMBuffer"), "Unexpected afpCode:\n\(afpCode)")

            let updCode = updEstProto.generateCode(indent: "", parser: parser)
            XCTAssertTrue(updCode.contains("Self.Transformer.Output"), "Unexpected updCode:\n\(updCode)")
        }
    }

    func testNSRefinedForSwiftClangExtensionDoesNotMergeIntoSwiftStruct() {
        let parser = Parser()
        parser.defaultModule = "AuthenticationServices"
        parser.primaryTargetModule = "AuthenticationServices"
        parser.modules["AuthenticationServices"] = TypeNode(name: "AuthenticationServices")
        let entries: [(mangled: String, demangled: String)] = [
            (
                mangled: "_$s22AuthenticationServices54ASAuthorizationPublicKeyCredentialPRFRegistrationInputVMn",
                demangled: "nominal type descriptor for AuthenticationServices.ASAuthorizationPublicKeyCredentialPRFRegistrationInput"
            ),
            (
                mangled: "_$s22AuthenticationServices54ASAuthorizationPublicKeyCredentialPRFRegistrationInputV15checkForSupportACvgZ",
                demangled: "static AuthenticationServices.ASAuthorizationPublicKeyCredentialPRFRegistrationInput.checkForSupport.getter : AuthenticationServices.ASAuthorizationPublicKeyCredentialPRFRegistrationInput"
            ),
            (
                mangled: "_$sSo54ASAuthorizationPublicKeyCredentialPRFRegistrationInputC22AuthenticationServicesE15checkForSupportABXDyFZ",
                demangled: "static (extension in AuthenticationServices):__C.ASAuthorizationPublicKeyCredentialPRFRegistrationInput.checkForSupport() -> Self"
            ),
        ]
        parser.discoverNominalTypes(demangledMap: entries, currentModule: "AuthenticationServices")
        for entry in entries {
            parser.precompute(demangled: entry.demangled, mangled: entry.mangled)
        }
        for entry in entries {
            parser.parse(mangled: entry.mangled, demangled: entry.demangled, currentModule: "AuthenticationServices")
        }
        guard let structNode = parser.modules["AuthenticationServices"]?.nestedTypes["ASAuthorizationPublicKeyCredentialPRFRegistrationInput"] else {
            XCTFail("Expected ASAuthorizationPublicKeyCredentialPRFRegistrationInput struct node in AuthenticationServices")
            return
        }
        let code = structNode.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("static var checkForSupport"), "Expected static var checkForSupport:\n\(code)")
        XCTAssertFalse(code.contains("static func checkForSupport("), "Unexpected static func checkForSupport() merged from __C:\n\(code)")
    }

    func testBatch18RealityFoundationAndRealityKitFixes() {
        // 1. Opaque optional default return value
        XCTAssertEqual(TypeNode.defaultReturnValue(for: "(some Sendable)?"), "fatalError()")

        let parser = Parser()
        parser.defaultModule = "RealityFoundation"
        parser.primaryTargetModule = "RealityFoundation"
        let mod = TypeNode(name: "RealityFoundation")
        parser.modules["RealityFoundation"] = mod

        // 2. effectiveMovedFromModule() + getGenericCount
        parser.discoveredGenerics["RealityKit.LoadRequest"] = 1
        parser.discoveredGenerics["RealityKit.Scene.Publisher"] = 1
        let loadReq = TypeNode(name: "LoadRequest")
        loadReq.kind = "class"
        loadReq.movedFromModule = "RealityKit"
        loadReq.parent = mod
        mod.nestedTypes["LoadRequest"] = loadReq
        parser.markGenericRecursive(node: loadReq)
        XCTAssertTrue(loadReq.isGeneric)
        XCTAssertEqual(loadReq.getGenericCount(parser: parser), 1)

        let scene = TypeNode(name: "Scene")
        scene.kind = "class"
        scene.movedFromModule = "RealityKit"
        scene.parent = mod
        let pub = TypeNode(name: "Publisher")
        pub.kind = "struct"
        pub.parent = scene
        scene.nestedTypes["Publisher"] = pub
        mod.nestedTypes["Scene"] = scene
        XCTAssertEqual(pub.effectiveMovedFromModule(), "RealityKit")
        parser.markGenericRecursive(node: scene)
        XCTAssertTrue(pub.isGeneric)
        XCTAssertEqual(pub.getGenericCount(parser: parser), 1)

        // 3. Nested same-named superclass qualification
        let outer = TypeNode(name: "_Proto_MeshDeformation_v1")
        outer.kind = "enum"
        outer.parent = mod
        let nestedRes = TypeNode(name: "Resource")
        nestedRes.kind = "class"
        nestedRes.baseClass = "Resource"
        nestedRes.parent = outer
        outer.nestedTypes["Resource"] = nestedRes
        mod.nestedTypes["_Proto_MeshDeformation_v1"] = outer
        let resCode = nestedRes.generateCode(indent: "", parser: parser)
        XCTAssertTrue(resCode.contains(": ___SHIELDED_RealityFoundation___.Resource"), "Unexpected resCode:\n\(resCode)")

        // 3b. Nested same-named protocol conformance qualification
        let nestedProtoRes = TypeNode(name: "Resource")
        nestedProtoRes.kind = "class"
        nestedProtoRes.conformances = ["Resource"]
        nestedProtoRes.parent = outer
        let protoResCode = nestedProtoRes.generateCode(indent: "", parser: parser)
        XCTAssertTrue(protoResCode.contains(": ___SHIELDED_RealityFoundation___.Resource"), "Unexpected protoResCode:\n\(protoResCode)")

        // 3c. collectRawSignatures reads originallyDefinedInExtensions
        parser.discoveredGenerics["RealityKit.IndexingIterator"] = 1
        let idxIter = TypeNode(name: "IndexingIterator")
        idxIter.kind = "struct"
        idxIter.movedFromModule = "RealityKit"
        idxIter.parent = mod
        idxIter.originallyDefinedInExtensions["RealityKit"] = [
            "init": .initializer("init(_elements: A, _position: A.Index)"),
            "next": .method(name: "next", signature: "next() -> A.Element?", isStatic: false)
        ]
        parser.markGenericRecursive(node: idxIter)
        let idxIterCode = idxIter.generateCode(indent: "", parser: parser)
        XCTAssertTrue(idxIterCode.contains("IndexingIterator<A: Swift.Collection>"), "Unexpected idxIterCode:\n\(idxIterCode)")

        // 4. SIMD3 constrained extension A -> Scalar rename
        let simd3 = TypeNode(name: "SIMD3")
        simd3.kind = "struct"
        simd3.constrainedExtensions["where A == Swift.Float"] = [
            "one": .property(name: "one", type: "SIMD3<Swift.Float>", isReadOnly: true, isStatic: true)
        ]
        let simdExt = simd3.generateExtensions(defaultModule: "RealityFoundation", parser: parser, path: "Swift")
        XCTAssertTrue(simdExt.contains("extension Swift.SIMD3 where Scalar == Swift.Float"), "Unexpected simdExt:\n\(simdExt)")

        // 5. ActionHandlerProtocol Self.ActionType.EntityAction.EventParameterType stripping
        let ahp = TypeNode(name: "ActionHandlerProtocol")
        ahp.kind = "protocol"
        ahp.parent = mod
        ahp.members["ActionType"] = .associatedType("associatedtype ActionType: EntityAction")
        ahp.constrainedExtensions["where Self.ActionType.EntityAction.EventParameterType: Decodable"] = [
            "register": .method(name: "register", signature: "register() -> ()", isStatic: true)
        ]
        let ahpExt = ahp.generateExtensions(defaultModule: "RealityFoundation", parser: parser, path: "")
        XCTAssertTrue(ahpExt.contains("Self.ActionType.EventParameterType: Decodable"), "Unexpected ahpExt:\n\(ahpExt)")

        // 6. Protocol extension default-implementation init is preserved, while unconstrained struct duplicate init is omitted
        let protoWithDefaultInit = TypeNode(name: "DefaultInitProto")
        protoWithDefaultInit.kind = "protocol"
        protoWithDefaultInit.parent = mod
        protoWithDefaultInit.members["init(x:)"] = .initializer("init(x: Swift.Int)")
        protoWithDefaultInit.extensionMembers["init(x:)"] = .initializer("init(x: Swift.Int)")
        mod.nestedTypes["DefaultInitProto"] = protoWithDefaultInit
        let protoExt = protoWithDefaultInit.generateExtensions(defaultModule: "RealityFoundation", parser: parser, path: "")
        XCTAssertTrue(protoExt.contains("extension DefaultInitProto") && protoExt.contains("public init(x: Swift.Int)"), "Expected protocol extension default init to be preserved:\n\(protoExt)")

        let structWithDupInit = TypeNode(name: "DupInitStruct")
        structWithDupInit.kind = "struct"
        structWithDupInit.parent = mod
        structWithDupInit.members["init()"] = .initializer("init()")
        structWithDupInit.extensionMembers["init()"] = .initializer("init()")
        mod.nestedTypes["DupInitStruct"] = structWithDupInit
        let structExt = structWithDupInit.generateExtensions(defaultModule: "RealityFoundation", parser: parser, path: "")
        XCTAssertFalse(structExt.contains("public init()"), "Expected unconstrained struct duplicate init to be omitted:\n\(structExt)")

        // 7. External protocol constrained extension (Swift.AsyncSequence with kind == "unknown") preserves where clause
        let swiftMod = TypeNode(name: "Swift")
        let asyncSeq = TypeNode(name: "AsyncSequence")
        asyncSeq.kind = "unknown"
        asyncSeq.parent = swiftMod
        swiftMod.nestedTypes["AsyncSequence"] = asyncSeq
        parser.modules["Swift"] = swiftMod
        asyncSeq.constrainedExtensions["where A.Element == Swift.Int"] = [
            "first": .property(name: "first", type: "A.Element", isReadOnly: true, isStatic: false)
        ]
        let asyncSeqExt = asyncSeq.generateExtensions(defaultModule: "RealityFoundation", parser: parser, path: "Swift")
        XCTAssertTrue(asyncSeqExt.contains("extension Swift.AsyncSequence where Self.Element == Swift.Int"), "Expected AsyncSequence where clause to be preserved:\n\(asyncSeqExt)")

        // 8. inheritProtocolMembers skips protocol methods returning standalone A (Self) on classes, while inheriting non-Self methods
        let providerProto = TypeNode(name: "ProviderProto")
        providerProto.kind = "protocol"
        providerProto.parent = mod
        providerProto.members["foo(_:)"] = .method(name: "foo", signature: "foo(_ arg1: Swift.Bool) -> A", isStatic: false)
        providerProto.members["addToLoadRequest(_:)"] = .method(name: "addToLoadRequest", signature: "addToLoadRequest(_ arg1: Swift.Int) -> ()", isStatic: false)
        mod.nestedTypes["ProviderProto"] = providerProto
        let nonFinalClass = TypeNode(name: "NonFinalConsumer")
        nonFinalClass.kind = "class"
        nonFinalClass.parent = mod
        nonFinalClass.conformances = ["ProviderProto"]
        mod.nestedTypes["NonFinalConsumer"] = nonFinalClass
        parser.applyTypeFixups()
        XCTAssertNil(nonFinalClass.members.values.first(where: { if case .method(let n, _, _) = $0 { return n == "foo" } else { return false } }), "Expected class not to inherit protocol method returning standalone A")
        XCTAssertNotNil(nonFinalClass.members.values.first(where: { if case .method(let n, _, _) = $0 { return n == "addToLoadRequest" } else { return false } }), "Expected class to inherit non-Self protocol method")

        // 9. Pass (d) generic bound inference applies local protocol bound (AnimatableData) and skips Decodable/Encodable
        let animStateProto = TypeNode(name: "AnimationStateProtocol")
        animStateProto.kind = "protocol"
        animStateProto.parent = mod
        animStateProto.members["ValueType"] = .associatedType("associatedtype ValueType: AnimatableData")
        animStateProto.members["ConfigType"] = .associatedType("associatedtype ConfigType: Decodable")
        animStateProto.members["defaultSource"] = .property(name: "defaultSource", type: "Self.ValueType?", isReadOnly: true, isStatic: false)
        animStateProto.members["configuration"] = .property(name: "configuration", type: "A.ConfigType", isReadOnly: true, isStatic: false)
        mod.nestedTypes["AnimationStateProtocol"] = animStateProto
        parser.discoveredGenerics["RealityFoundation.AnimStateStruct"] = 2
        let animStruct = TypeNode(name: "AnimStateStruct")
        animStruct.kind = "struct"
        animStruct.parent = mod
        animStruct.conformances = ["AnimationStateProtocol"]
        animStruct.members["defaultSource"] = .property(name: "defaultSource", type: "A?", isReadOnly: true, isStatic: false)
        animStruct.members["configuration"] = .property(name: "configuration", type: "B", isReadOnly: true, isStatic: false)
        mod.nestedTypes["AnimStateStruct"] = animStruct
        parser.markGenericRecursive(node: animStruct)
        let animCode = animStruct.generateCode(indent: "", parser: parser)
        XCTAssertTrue(animCode.contains("AnimStateStruct<A: AnimatableData, B>"), "Expected A: AnimatableData and bare B (skipping Decodable):\n\(animCode)")
    }

    func testBatch19AppKitFixes() {
        let parser = Parser()
        parser.defaultModule = "AppKit"
        parser.primaryTargetModule = "AppKit"
        let mod = TypeNode(name: "AppKit")
        parser.modules["AppKit"] = mod

        // 1. Generic class with objcExplicitName omits @objc(...)
        parser.discoveredGenerics["AppKit.NSCollectionViewDiffableDataSource"] = 2
        let diffDS = TypeNode(name: "NSCollectionViewDiffableDataSource")
        diffDS.kind = "class"
        diffDS.baseClass = "NSObject"
        diffDS.objcExplicitName = "NSCollectionViewDiffableDataSource<Any, Any>"
        diffDS.parent = mod
        mod.nestedTypes["NSCollectionViewDiffableDataSource"] = diffDS
        parser.markGenericRecursive(node: diffDS)
        let diffDSCode = diffDS.generateCode(indent: "", parser: parser)
        XCTAssertFalse(diffDSCode.contains("@objc("), "Expected generic class to omit @objc(...):\n\(diffDSCode)")

        // 2. _Default_ struct synthesis replaces standalone A with Self
        let awaitable = TypeNode(name: "Awaitable")
        awaitable.kind = "protocol"
        awaitable.parent = mod
        awaitable.members["perform"] = .method(name: "perform", signature: "perform(action: Swift.Int) async -> A", isStatic: true)
        mod.nestedTypes["Awaitable"] = awaitable
        let actionProto = TypeNode(name: "ActionProto")
        actionProto.kind = "protocol"
        actionProto.parent = mod
        actionProto.members["ResultType"] = .associatedType("associatedtype ResultType: Awaitable")
        mod.nestedTypes["ActionProto"] = actionProto
        let actionStruct = TypeNode(name: "SampleAction")
        actionStruct.kind = "struct"
        actionStruct.parent = mod
        actionStruct.conformances = ["ActionProto"]
        mod.nestedTypes["SampleAction"] = actionStruct
        let actionCode = actionStruct.generateCode(indent: "", parser: parser)
        XCTAssertTrue(actionCode.contains("struct _Default_ResultType: Awaitable"), "Expected _Default_ResultType struct:\n\(actionCode)")
        XCTAssertTrue(actionCode.contains("-> Self"), "Expected standalone A replaced with Self in _Default_ResultType:\n\(actionCode)")
        XCTAssertFalse(actionCode.contains("-> A"), "Unexpected bare A in _Default_ResultType:\n\(actionCode)")

        // 3. NSObject subclass method didChangeValue(forKey:) emits override
        let scrollPocket = TypeNode(name: "NSScrollPocket")
        scrollPocket.kind = "class"
        scrollPocket.baseClass = "NSObject"
        scrollPocket.parent = mod
        scrollPocket.members["didChangeValue(forKey:)"] = .method(name: "didChangeValue", signature: "didChangeValue(forKey: Swift.String) -> ()", isStatic: false)
        mod.nestedTypes["NSScrollPocket"] = scrollPocket
        let pocketCode = scrollPocket.generateCode(indent: "", parser: parser)
        XCTAssertTrue(pocketCode.contains("public override func didChangeValue(forKey:"), "Expected override on didChangeValue(forKey:):\n\(pocketCode)")

        // 4. AttributedStringKey + ObjectiveCConvertibleAttributedStringKey infers Value from decode(from:) and synthesizes ObjC conversion members
        let attrKey = TypeNode(name: "UnderlineStyleAttribute")
        attrKey.kind = "enum"
        attrKey.parent = mod
        attrKey.conformances = ["AttributedStringKey", "ObjectiveCConvertibleAttributedStringKey"]
        attrKey.members["decode(from:)"] = .method(name: "decode", signature: "decode(from: Swift.Decoder) throws -> NSUnderlineStyle", isStatic: true)
        mod.nestedTypes["UnderlineStyleAttribute"] = attrKey
        let attrCode = attrKey.generateCode(indent: "", parser: parser)
        XCTAssertTrue(attrCode.contains("public typealias Value = NSUnderlineStyle"), "Expected Value inferred from decode(from:):\n\(attrCode)")
        XCTAssertTrue(attrCode.contains("public typealias ObjectiveCValue = NSObject"), "Expected ObjectiveCValue synthesized:\n\(attrCode)")
        XCTAssertTrue(attrCode.contains("public static func objectiveCValue(for value: Value) throws -> ObjectiveCValue"), "Expected objectiveCValue(for:) synthesized:\n\(attrCode)")
        XCTAssertTrue(attrCode.contains("public static func value(for object: ObjectiveCValue) throws -> Value"), "Expected value(for:) synthesized:\n\(attrCode)")

        // 5. Struct conforming to _ObjectiveCBridgeable without _bridgeToObjectiveC synthesizes _ObjectiveCType and 4 bridge methods
        let bridgeStruct = TypeNode(name: "FormattingDescriptor")
        bridgeStruct.kind = "struct"
        bridgeStruct.parent = mod
        bridgeStruct.conformances = ["any _ObjectiveCBridgeable"]
        mod.nestedTypes["FormattingDescriptor"] = bridgeStruct
        let bridgeCode = bridgeStruct.generateCode(indent: "", parser: parser)
        XCTAssertTrue(bridgeCode.contains("public typealias _ObjectiveCType = NSObject"), "Expected _ObjectiveCType synthesized:\n\(bridgeCode)")
        XCTAssertTrue(bridgeCode.contains("public func _bridgeToObjectiveC() -> NSObject"), "Expected _bridgeToObjectiveC synthesized:\n\(bridgeCode)")
        XCTAssertTrue(bridgeCode.contains("public static func _forceBridgeFromObjectiveC(_ source: NSObject, result: inout Self?)"), "Expected _forceBridgeFromObjectiveC synthesized:\n\(bridgeCode)")
        XCTAssertTrue(bridgeCode.contains("public static func _conditionallyBridgeFromObjectiveC(_ source: NSObject, result: inout Self?) -> Swift.Bool"), "Expected _conditionallyBridgeFromObjectiveC synthesized:\n\(bridgeCode)")
        XCTAssertTrue(bridgeCode.contains("public static func _unconditionallyBridgeFromObjectiveC(_ source: NSObject?) -> Self"), "Expected _unconditionallyBridgeFromObjectiveC synthesized:\n\(bridgeCode)")

        // 6. ObjectiveCConvertibleAttributedStringKey infers ObjectiveCValue from objectiveCValue(for:) return type
        let glyphKey = TypeNode(name: "AdaptiveImageGlyphAttribute")
        glyphKey.kind = "enum"
        glyphKey.parent = mod
        glyphKey.conformances = ["AttributedStringKey", "ObjectiveCConvertibleAttributedStringKey"]
        glyphKey.members["objectiveCValue(for:)"] = .method(name: "objectiveCValue", signature: "objectiveCValue(for: AttributedString.AdaptiveImageGlyph) throws -> NSAdaptiveImageGlyph", isStatic: true)
        mod.nestedTypes["AdaptiveImageGlyphAttribute"] = glyphKey
        let glyphCode = glyphKey.generateCode(indent: "", parser: parser)
        XCTAssertTrue(glyphCode.contains("public typealias ObjectiveCValue = NSAdaptiveImageGlyph"), "Expected ObjectiveCValue inferred as NSAdaptiveImageGlyph:\n\(glyphCode)")
    }

    func testBatch20FoundationFixes() {
        let parser = Parser()
        parser.defaultModule = "Foundation"
        parser.primaryTargetModule = "Foundation"
        let mod = TypeNode(name: "Foundation")
        parser.modules["Foundation"] = mod

        // 1. `< where ...>` extension constraint brackets do not mark types generic in precompute()
        parser.precompute(demangled: "Foundation.Measurement<UnitInformationStorage>.FormatStyle< where A == UnitInformationStorage>.ByteCount")
        XCTAssertNil(parser.discoveredGenerics["FormatStyle"], "Expected `< where ...>` not to mark FormatStyle generic")
        XCTAssertNil(parser.discoveredNestedGenericPairs["Measurement.FormatStyle"], "Expected `< where ...>` not to record Measurement.FormatStyle as generic pair")

        // 2. discoverNominalTypes strips balanced angle brackets and does not overwrite top-level stdlibTypeExtensions
        parser.discoverNominalTypes(
            demangledMap: [
                ("s10Foundation11MeasurementV11FormatStyleV", "nominal type descriptor for (extension in Foundation):Foundation.Measurement< where A: __C.NSDimension>.FormatStyle"),
                ("s10Foundation11FormatStyleP", "protocol descriptor for Foundation.FormatStyle"),
            ],
            currentModule: "Foundation"
        )
        XCTAssertNil(parser.stdlibTypeExtensions["FormatStyle"], "Expected self-module nested type not to be registered in stdlibTypeExtensions")
        XCTAssertNotNil(parser.modules["Foundation"]?.nestedTypes["Measurement"]?.nestedTypes["FormatStyle"], "Expected FormatStyle nested under Foundation.Measurement")
        XCTAssertEqual(parser.modules["Foundation"]?.nestedTypes["FormatStyle"]?.kind, "protocol", "Expected top-level Foundation.FormatStyle to remain a protocol")

        // 3. generateExtensions resolves __StdlibExt_ nodes to their real Swift path
        let cMod = TypeNode(name: "__C")
        parser.modules["__C"] = cMod
        let msgId = TypeNode(name: "__StdlibExt___C_NSNotificationCenter_MessageIdentifier")
        msgId.kind = "protocol"
        msgId.parent = mod
        mod.nestedTypes[msgId.name] = msgId
        parser.stdlibTypeExtensions[msgId.name] = ("__C", "NSNotificationCenter", "MessageIdentifier")
        msgId.constrainedExtensions["where Self == NSNotificationCenter.BaseMessageIdentifier<Calendar.CalendarDayChangedMessage>"] = [
            "calendarDayChanged": .property(name: "calendarDayChanged", type: "NSNotificationCenter.BaseMessageIdentifier<Calendar.CalendarDayChangedMessage>", isReadOnly: true, isStatic: true)
        ]
        let msgIdExt = msgId.generateExtensions(defaultModule: "Foundation", parser: parser, path: "")
        XCTAssertTrue(msgIdExt.contains("extension NSNotificationCenter.MessageIdentifier where Self =="), "Expected real Swift path in extension:\n\(msgIdExt)")
        XCTAssertFalse(msgIdExt.contains("__StdlibExt_"), "Unexpected internal __StdlibExt_ name in extension:\n\(msgIdExt)")

        // 4. CollectionOfOne / EmptyCollection / Repeated / RangeSet / Slice extension placeholder renames
        let swiftMod = TypeNode(name: "Swift")
        parser.modules["Swift"] = swiftMod
        for (typeName, expectedParam) in [("CollectionOfOne", "Element"), ("EmptyCollection", "Element"), ("Repeated", "Element"), ("RangeSet", "Bound"), ("Slice", "Base")] {
            let node = TypeNode(name: typeName)
            node.parent = swiftMod
            swiftMod.nestedTypes[typeName] = node
            node.constrainedExtensions["where A == Swift.UInt8"] = [
                "flag": .property(name: "flag", type: "Swift.Bool", isReadOnly: true, isStatic: false)
            ]
            let ext = node.generateExtensions(defaultModule: "Foundation", parser: parser, path: "Swift")
            XCTAssertTrue(ext.contains("extension Swift.\(typeName) where \(expectedParam) == Swift.UInt8"), "Expected \(typeName) constraint to rename A -> \(expectedParam):\n\(ext)")
        }

        // 5. postProcessFoundation is idempotent for InlinePresentationIntentAttribute decode/encode
        let sample = """
                public enum InlinePresentationIntentAttribute: AttributedStringKey, DecodableAttributedStringKey, EncodableAttributedStringKey, ObjectiveCConvertibleAttributedStringKey {
                    case _mock
                }
        """
        let once = SwiftInterfaceGen.postProcessFoundation(sample, parser: parser)
        let twice = SwiftInterfaceGen.postProcessFoundation(once, parser: parser)
        XCTAssertEqual(twice.components(separatedBy: "public static func decode(from decoder:").count - 1, 1, "Expected decode(from:) emitted exactly once")
        XCTAssertEqual(twice.components(separatedBy: "public static func encode(_ value:").count - 1, 1, "Expected encode(_:to:) emitted exactly once")
    }

    func testBatch21SwiftUIFixes() {
        // 1. TypeNode.genericPlaceholder(at:) safely handles >10 generic params (SwiftUICore SIGTRAP fix)
        XCTAssertEqual(TypeNode.genericPlaceholder(at: 0), "A")
        XCTAssertEqual(TypeNode.genericPlaceholder(at: 11), "L")
        XCTAssertEqual(TypeNode.genericPlaceholder(at: 25), "Z")
        XCTAssertEqual(TypeNode.genericPlaceholder(at: 26), "T26")

        let parser = Parser()
        parser.defaultModule = "SwiftUICore"
        parser.primaryTargetModule = "SwiftUICore"
        let mod = TypeNode(name: "SwiftUICore")
        parser.modules["SwiftUICore"] = mod
        parser.discoveredGenerics["SwiftUICore.WideGeneric"] = 12
        let wide = TypeNode(name: "WideGeneric")
        wide.kind = "struct"
        wide.parent = mod
        mod.nestedTypes["WideGeneric"] = wide
        parser.markGenericRecursive(node: wide)
        let wideCode = wide.generateCode(indent: "", parser: parser)
        XCTAssertTrue(wideCode.contains("WideGeneric<A, B, C, D, E, F, G, H, I, J, K, L>"), "Expected 12 generic placeholders without crash:\n\(wideCode)")

        // 2. Undeclared _VariadicView_Root / _Test SPI stubs emit as protocol
        let stubbed = SwiftInterfaceGen.postProcess("public struct GridLayout: _VariadicView_Root, _Test {}\n", parser: parser)
        XCTAssertTrue(stubbed.contains("public protocol _VariadicView_Root {}"), "Expected _VariadicView_Root protocol stub:\n\(stubbed)")
        XCTAssertTrue(stubbed.contains("public protocol _Test {}"), "Expected _Test protocol stub:\n\(stubbed)")

        // 3. postProcessSwiftUI rewrites and idempotency
        let uiParser = Parser()
        uiParser.defaultModule = "SwiftUI"
        let sample = """
        public func f(_ x: AXCustomContentImportance) {}
        extension CustomHoverEffect {
            public static func overlay<A, B>(alignment: Alignment, effect: B, content: @escaping () -> A) -> _OverlayViewHoverEffect<A, B> where A == _OverlayViewHoverEffect<A, B>, A: View, B: CustomHoverEffect { fatalError() }
        }
        extension DocumentGroup where A.ReadableDocument.Reader.Source == URL {
        }
        extension Foo {
            public static func reduce((), ()) -> () {}
        }
        extension Section where A: TableRowContent, B: TableRowContent {
            public init<A1, B1>(_ arg1: B1, isExpanded: Binding<Swift.Bool>, content: () -> B) where A == TableHeader<A1, Text>, B1: Swift.StringProtocol { fatalError() }
        }
        """
        let once = SwiftInterfaceGen.postProcessSwiftUI(sample, parser: uiParser)
        let twice = SwiftInterfaceGen.postProcessSwiftUI(once, parser: uiParser)
        XCTAssertEqual(once, twice, "Expected postProcessSwiftUI to be idempotent")
        XCTAssertTrue(once.contains("AXCustomContent.Importance"))
        XCTAssertTrue(once.contains("where Self == _OverlayViewHoverEffect<A, B>,"))
        XCTAssertTrue(once.contains("A.Reader.Source == URL"))
        XCTAssertTrue(once.contains("public static func reduce(_ arg1: (), _ arg2: ()) -> () {}"))
        XCTAssertTrue(once.contains("public init<B1>(_ arg1: B1, isExpanded: Binding<Swift.Bool>, content: () -> B) where B1: Swift.StringProtocol"), "Expected top-level comma splitting inside where:\n\(once)")
    }

    func testBatch22AppIntentsFixes() {
        // 1. Model.swift collects method generic parameters beyond J1 (e.g. K1, L1)
        let parser = Parser()
        parser.defaultModule = "AppIntents"
        parser.primaryTargetModule = "AppIntents"
        let mod = TypeNode(name: "AppIntents")
        parser.modules["AppIntents"] = mod
        let wide = TypeNode(name: "WideBuilder")
        wide.kind = "struct"
        wide.parent = mod
        wide.members["build"] = .method(name: "build", signature: "build(_ a: K1, _ b: L1) -> ()", isStatic: true)
        mod.nestedTypes["WideBuilder"] = wide
        let wideCode = wide.generateCode(indent: "", parser: parser)
        XCTAssertTrue(wideCode.contains("public static func build<K1, L1>(_ a: K1, _ b: L1)"), "Expected K1/L1 generic params collected:\n\(wideCode)")

        // 2. postProcessAppIntents idempotency and core rewrites
        let sample = """
        @_fixed_layout public class EntityProperty<A>: AnyIntentValue, CustomStringConvertible {
        }
        @_fixed_layout public class IntentParameter<A>: AnyIntentValue {
        }
        public protocol ShowInAppSearchResultsIntent: SystemIntent {
            static var searchScopes: Any { get }
        }
        public struct IntentItemCollection<A>: ResultsCollection {
        }
        public struct SampleHolder {
            public var dict: [Any : DisplayRepresentation] { return [:] }
            public var set: Set<Any> { return [] }
            public var spec: ResolverSpecificationBuilder<Int>.Specification<Any, Any> { fatalError() }
            public init<A1>(x: A1, y: AB1, z: BB1) { fatalError() }
        }
        """
        let once = SwiftInterfaceGen.postProcessAppIntents(sample, parser: parser)
        let twice = SwiftInterfaceGen.postProcessAppIntents(once, parser: parser)
        XCTAssertEqual(once, twice, "Expected postProcessAppIntents to be idempotent")
        XCTAssertTrue(once.contains("public class EntityProperty<A: _IntentValue>:"))
        XCTAssertTrue(once.contains("public class IntentParameter<A: _IntentValue>:"))
        XCTAssertTrue(once.contains("static var searchScopes: Self.Criteria.SearchScopes { get }"))
        XCTAssertTrue(once.contains("public struct IntentItemCollection<A: _IntentValue>: ResultsCollection {\n    public typealias Result = A"))
        XCTAssertTrue(once.contains("[AnyHashable : DisplayRepresentation]"))
        XCTAssertTrue(once.contains("Set<AnyHashable>"))
        XCTAssertTrue(once.contains(".Specification<Any>"))
        XCTAssertTrue(once.contains("public init<A1, AB1, BB1>(x: A1, y: AB1, z: BB1)"), "Expected AB1/BB1 added:\n\(once)")
        XCTAssertEqual(twice.components(separatedBy: "extension AppSchema.Intent: AppSchemaIntent {}").count - 1, 1)
        XCTAssertEqual(twice.components(separatedBy: "public struct ConversionContext: Hashable, Sendable {}").count - 1, 1)
    }

    func testBatch23SwiftUICoreFixes() {
        let parser = Parser()
        parser.defaultModule = "SwiftUICore"
        let sample = """
        public struct __C_NSCalendarUnit: Hashable, Codable, Sendable {}
        public func f(_ u: NSCalendarUnit, _ fmt: NSFormatter, _ cg: CGFontRef, _ ct: CTFontDescriptorRef, _ l: CTLineRef, _ p: CGPDFPageRef) {}
        public func visitStyle<GenericA>(_ arg1: inout GenericA) -> () where GenericA: StyleContextVisitor,  GenericA: ~Copyable {}
        public static func acceptsAny<GenericA>(_ arg1: repeat GenericA.Type) -> Swift.Bool where GenericA: StyleContext { fatalError() }
        public struct AnimatableValues<each A, B, C, D, E, F, G, H, I, J, K, L> {
            public static var zero: AnimatableValues<A, B, C, D, E, F, G, H, I, J, K, L> { get { fatalError() } }
        }
        public struct Anchor<A> {
            public struct Source<B>: Codable, Hashable, @unchecked Sendable {}
        }
        public struct KeyframeTrackContentBuilder<A> {
            public struct Conditional<B>: KeyframeTrackContent {}
        }
        public struct Mod {
            public var body: A.Body { get { fatalError() } }
            public func body(content: _ViewModifier_Content<A>) -> A.Body { fatalError() }
        }
        public struct Holder {
            public static let typeCache: Mutex<[ObjectIdentifier : TupleTypeDescription<ViewDescriptor>]>
        }
        public struct ProtoHolder {
            public func encode(to: inout ProtobufEncoder) -> () {}
            public func encode(to: inout ProtobufEncoder) throws -> () {}
        }
        public struct Path: Equatable, LosslessStringConvertible, Animatable, CustomStringConvertible, InsettableShape, Shape, View, ViewTransformable {
            public func convertGlobal(to: CoordinateSpace, transform: ViewTransform) -> () {}
            public func convert(from: CoordinateSpace, transform: ViewTransform) -> () {}
        }
        """
        let once = SwiftInterfaceGen.postProcessSwiftUICore(sample, parser: parser)
        let twice = SwiftInterfaceGen.postProcessSwiftUICore(once, parser: parser)
        XCTAssertEqual(once, twice, "Expected postProcessSwiftUICore to be idempotent")
        XCTAssertTrue(once.contains("import CoreText\n"))
        XCTAssertTrue(once.contains("import QuartzCore\n"))
        XCTAssertFalse(once.contains("import AppKit\n"))
        XCTAssertTrue(once.contains("public struct __C_NSCalendarUnit:"))
        XCTAssertTrue(once.contains("NSCalendar.Unit"))
        XCTAssertTrue(once.contains("Formatter"))
        XCTAssertTrue(once.contains("CGFont"))
        XCTAssertTrue(once.contains("CTFontDescriptor"))
        XCTAssertTrue(once.contains("CTLine"))
        XCTAssertTrue(once.contains("CGPDFPage"))
        XCTAssertFalse(once.contains("~Copyable"))
        XCTAssertTrue(once.contains("acceptsAny<each GenericA>(_ arg1: repeat (each GenericA).Type) -> Swift.Bool where repeat each GenericA: StyleContext"))
        XCTAssertTrue(once.contains("public static var zero: Self"))
        XCTAssertTrue(once.contains("public struct Source: Codable, Hashable, @unchecked Sendable"))
        XCTAssertTrue(once.contains("public struct Conditional<X, Y, Z>: KeyframeTrackContent"))
        XCTAssertTrue(once.contains("public var body: Never { get { fatalError() } }"))
        XCTAssertTrue(once.contains("public func body(content: _ViewModifier_Content<Self>) -> Never { fatalError() }"))
        XCTAssertTrue(once.contains("= Mutex([:])"))
        XCTAssertEqual(once.components(separatedBy: "func encode(to: inout ProtobufEncoder)").count - 1, 1)
        XCTAssertTrue(once.contains("convertGlobal(from: CoordinateSpace, transform: ViewTransform)"))
        XCTAssertTrue(once.contains("convert(to: CoordinateSpace, transform: ViewTransform)"))
        XCTAssertEqual(twice.components(separatedBy: "extension Never: View,").count - 1, 1)
        XCTAssertEqual(twice.components(separatedBy: "struct AttributeDependencies").count - 1, 1)
        XCTAssertEqual(twice.components(separatedBy: "struct _AccessList").count - 1, 1)
        XCTAssertEqual(twice.components(separatedBy: "public struct _StubViewInput: ViewInput").count - 1, 1)
    }

    func testBatch24CuratedStubRecovery() {
        // 1. stripLongNumbers preserves embedded >=5-digit runs followed by identifier chars
        XCTAssertEqual("ISO18013MobileDocumentRequest".stripLongNumbers(), "ISO18013MobileDocumentRequest")
        XCTAssertEqual("ISO18013MobileDocumentResponse".stripLongNumbers(), "ISO18013MobileDocumentResponse")
        XCTAssertEqual("Bool12345".stripLongNumbers(), "Bool")
        XCTAssertEqual("Foo99999)".stripLongNumbers(), "Foo)")

        // 2. HealthKit postProcess rewrites for macOS 27.3 SDK-delta stub recovery
        let parser = Parser()
        parser.defaultModule = "HealthKit"
        let sample = """
        public struct _HKQuantityDistributionData: Hashable, Sendable {}
        public var countProvider: SleepMetrics.Counts { get { fatalError() } }
        public var durationProvider: SleepMetrics.Durations { get { fatalError() } }
        extension Array: SleepDurationProviding where Element: SleepDurationProviding {
        }
        public struct WriteConfiguration<A, B>: Codable {
            public init(create: [B], delete: [Any], configuration: A) { fatalError() }
        }
        public protocol WriteModelProtocol {
            associatedtype IdentifierKind: Equatable
            var identifier: Self.IdentifierKind { get }
        }
        public struct SleepSessionQueryAnchor<A>: Codable, Hashable {
            public init(range: Any, configuration: Any, maxDependentTypeAnchor: Swift.Int64, sleepAnalysisSourceOrderAnchor: Swift.Int64, demoDataVersion: SleepVitalsDemoDataVersion?) { fatalError() }
            public var configuration: Any { get { fatalError() } set {} }
            public var hashValue: Swift.Int { get { fatalError() } }
            public var maxDependentTypeAnchor: Swift.Int64 { get { fatalError() } set {} }
            public var range: Any { get { fatalError() } set {} }
        }
        public enum SleepVitalsDemoDataVersion: Int, Hashable, RawRepresentable {
            case _mock
        }
        public protocol WriteableHealthType: HealthType {
            func write(create: [Self.WriteModelKind], delete: [Any], configuration: Self.WriteConfigurationKind) -> WriteQueryDescriptor<Self.WriteConfigurationKind, Self.WriteModelKind>
            associatedtype WriteModelKind: Decodable
            associatedtype WriteConfigurationKind: Codable
        }
        public protocol MutableHealthType: HealthType {
            func mutate(models: [Self.MutateModelKind], configuration: Self.MutateConfigurationKind) -> MutateQueryDescriptor<Self.MutateConfigurationKind, Self.MutateModelKind>
            associatedtype MutateModelKind: Decodable
            associatedtype MutateConfigurationKind: Codable
        }
        public protocol QueryableByIdHealthType: HealthType {
            associatedtype QueryByIdModelKind: Codable
            func query(id: Any) -> QueryByIdQueryDescriptor<Self.QueryByIdModelKind>
        }
        public protocol WriteQueryDescriptorProtocol: QueryDescriptor {
            associatedtype WriteModelKind
            var create: [Self.ModelKind] { get }
            var delete: [Any] { get }
            associatedtype WriteConfigurationKind
        }
        public protocol MutateQueryDescriptorProtocol: QueryDescriptor {
            var models: [Self.ModelKind] { get }
            associatedtype MutateModelKind
            associatedtype MutateConfigurationKind
        }
        public struct Coherence_CRContext: Hashable, Codable, Sendable {}
        public struct HealthUtilities_DiagnosticOutputEnvironment: Hashable, Codable, Sendable {}
        public func write<GenericA>(queryDescriptor: GenericA, eventHandler: @escaping @Sendable (Swift.Result<(), any Error>) -> ()) -> QueryToken where GenericA: WriteQueryDescriptorProtocol { fatalError() }
        """
        let out = SwiftInterfaceGen.postProcessHealthKitPart2(sample, parser: parser)
        XCTAssertFalse(out.contains("public struct _HKQuantityDistributionData: Hashable, Sendable {}"))
        XCTAssertTrue(out.contains("public var countProvider: some SleepCountProviding { get { return dummyDefaultValue() as SleepMetrics.Counts } }"))
        XCTAssertTrue(out.contains("public var durationProvider: some SleepDurationProviding { get { return dummyDefaultValue() as SleepMetrics.Durations } }"))
        XCTAssertTrue(out.contains("extension Array: SleepAverageProviding, SleepAverageProvidingSequence, SleepCountProviding, SleepCountProvidingSequence, SleepDurationProviding, SleepDurationProvidingSequence where Element: SleepDurationProviding {"))
        XCTAssertTrue(out.contains("associatedtype IdentifierKind: Equatable"))
        XCTAssertFalse(out.contains("associatedtype IdentifierKind: Codable & Equatable"))
        XCTAssertTrue(out.contains("public struct WriteConfiguration<A: Codable, B: Codable & WriteModelProtocol>: Codable where B.IdentifierKind: Codable {"))
        XCTAssertTrue(out.contains("public struct SleepSessionQueryAnchor<A: SleepSessionResultProviding>: Codable, Hashable {"))
        XCTAssertTrue(out.contains("public enum SleepVitalsDemoDataVersion: Int, Codable, Hashable, RawRepresentable {"))
        XCTAssertTrue(out.contains("public protocol WriteableHealthType: HealthType where Self.WriteModelKind.IdentifierKind: Codable {"))
        XCTAssertTrue(out.contains("public protocol MutableHealthType: HealthType where Self.MutateModelKind.IdentifierKind: Codable {"))
        XCTAssertTrue(out.contains("public protocol QueryableByIdHealthType: HealthType where Self.QueryByIdModelKind.IdentifierKind: Codable {"))
        XCTAssertTrue(out.contains("public protocol WriteQueryDescriptorProtocol: QueryDescriptor where Self.ModelKind: Codable & WriteModelProtocol, Self.ModelKind.IdentifierKind: Codable {"))
        XCTAssertTrue(out.contains("public protocol MutateQueryDescriptorProtocol: QueryDescriptor where Self.ModelKind: Codable & WriteModelProtocol, Self.ModelKind.IdentifierKind: Codable {"))
        XCTAssertFalse(out.contains("public struct Coherence_CRContext: Hashable, Codable, Sendable {}"))
        XCTAssertTrue(out.contains("// @stub-kind: class Coherence.CRContext\nextension Coherence.CRContext {\n    public static var sharedCoherenceContext: Coherence.CRContext { get { fatalError() } }\n}"))
        XCTAssertFalse(out.contains("public struct HealthUtilities_DiagnosticOutputEnvironment: Hashable, Codable, Sendable {}"))
        XCTAssertTrue(out.contains("extension HealthUtilities.DiagnosticOutputEnvironment {\n    public static var sharedLocationOffsetter: LocationOffsetter? { get { return nil } }\n    public static func withObfuscation<A>(_ arg1: LocationOffsetter, operation: () throws -> A) throws -> A { fatalError() }\n}"))
        XCTAssertTrue(out.contains("func write<GenericA, GenericB, GenericC>(queryDescriptor: GenericA, eventHandler:"))
    }

    func testSmallStubFrameworkRecovery() {
        // SuggestedActions
        do {
            let parser = Parser()
            parser.defaultModule = "SuggestedActions"
            let sample = "import SwiftUI\npublic struct SuggestedActionsView: SwiftUI.View {\n    public init(actionSchemas: [AssistantActionSuggestion.ModalSchemaContext.ActionSchema]) { fatalError() }\n}\n"
            let once = SwiftInterfaceGen.postProcess(sample, parser: parser)
            let twice = SwiftInterfaceGen.postProcess(once, parser: parser)
            XCTAssertTrue(once.contains("// @stub-kind: enum AssistantActionSuggestion.ModalSchemaContext.ActionSchema"))
            XCTAssertTrue(once.contains("func suggestedActionsLayout(_ arg1: SwiftUI.Axis) -> some SwiftUI.View"))
            XCTAssertEqual(twice.components(separatedBy: "func suggestedActionsLayout(").count - 1, 1)
        }

        // CompositorServices
        do {
            let parser = Parser()
            parser.defaultModule = "CompositorServices"
            let sample = """
            public struct __C_cp_tracking_area_identifier: Hashable, Codable, Sendable {}
            public var trackingAreaIdentifier: __C.cp_tracking_area_identifier { get { fatalError() } }
            public var cError: __C.cp_layer_renderer_configuration_error_code { get { fatalError() } }
            """
            let once = SwiftInterfaceGen.postProcess(sample, parser: parser)
            let twice = SwiftInterfaceGen.postProcess(once, parser: parser)
            XCTAssertFalse(once.contains("public struct __C_cp_tracking_area_identifier: Hashable, Codable, Sendable {}"))
            XCTAssertTrue(once.contains("public var trackingAreaIdentifier: cp_tracking_area_identifier"))
            XCTAssertTrue(once.contains("public var cError: cp_layer_renderer_configuration_error_code"))
            XCTAssertEqual(twice.components(separatedBy: "var trackingAreaIdentifier:").count - 1, 1)
            XCTAssertEqual(twice.components(separatedBy: "var cError:").count - 1, 1)
        }

        // _DeviceActivity_SwiftUI
        do {
            let parser = Parser()
            parser.defaultModule = "_DeviceActivity_SwiftUI"
            let sample = "public func next() async -> Any? { return nil }\n"
            let once = SwiftInterfaceGen.postProcess(sample, parser: parser)
            let twice = SwiftInterfaceGen.postProcess(once, parser: parser)
            XCTAssertTrue(once.contains("public func next() async -> B? { return nil }"))
            XCTAssertTrue(once.contains("extension DeviceActivity.DeviceActivityFilter.SegmentInterval"))
            XCTAssertEqual(twice.components(separatedBy: "extension DeviceActivity.DeviceActivityFilter.SegmentInterval").count - 1, 1)
        }

        // TelephonyMessagingKit
        do {
            let parser = Parser()
            parser.defaultModule = "TelephonyMessagingKit"
            let sample = """
            public protocol XPCMessage: Codable {
                associatedtype Reply: Decodable
            }
            public struct XPCPeerMessage<A>: Codable, Hashable, @unchecked Sendable {
                public func replySuccess() -> () {}
                public func reply(_ arg1: @Sendable (A) throws -> Any) -> () { fatalError() }
                public func reply(_ arg1: @escaping @Sendable (A) async throws -> Any) -> () { fatalError() }
                public func reply(returning: Any) -> () {}
            }
            public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) async throws -> ()) -> () where GenericA: Messaging.Message { fatalError() }
            public final func sendMessage<GenericA>(_ arg1: GenericA, matching: Swift.String, options: Server.SendOptions) -> () where GenericA: Messaging.Message {}
            """
            let once = SwiftInterfaceGen.postProcess(sample, parser: parser)
            let twice = SwiftInterfaceGen.postProcess(once, parser: parser)
            XCTAssertTrue(once.contains("associatedtype Reply: Codable"))
            XCTAssertTrue(once.contains("public struct XPCPeerMessage<A: XPCMessage>: Codable, Hashable, @unchecked Sendable {"))
            XCTAssertTrue(once.contains("public func replySuccess() -> () where A.Reply == Swift.Never {}"))
            XCTAssertFalse(once.contains("extension XPCPeerMessage"))
            XCTAssertTrue(once.contains("public func reply(returning: A.Reply) -> () {}"))
            XCTAssertTrue(once.contains("where GenericA: Messaging.Message { fatalError() }"))
            XCTAssertTrue(once.contains("where GenericA: Messaging.Message, GenericA.Reply == Swift.Never { fatalError() }"))
            XCTAssertTrue(once.contains("where GenericA: Messaging.Message, GenericA.Reply == Swift.Never {}"))
            XCTAssertEqual(twice.components(separatedBy: "GenericA: Messaging.Message, GenericA.Reply == Swift.Never { fatalError() }").count - 1, 1)
        }

        // BackgroundAssets
        do {
            let parser = Parser()
            parser.defaultModule = "BackgroundAssets"
            let sample = """
            public struct __C_BAContentRequest: Hashable, Codable, Sendable {}
            public struct __C_BASizeCalculationMethod: Hashable, Codable, Sendable {}
            public typealias BAContentRequest = __C_BAContentRequest
            public typealias BASizeCalculationMethod = __C_BASizeCalculationMethod
            public protocol ManagedDownloaderExtension: BADownloaderExtension {
                func shouldDownload(_ arg1: AssetPack) -> Swift.Bool
            }
            public struct ManagedDownloaderExtension_ExtensionFoundation {
                public protocol AppExtension {
                    associatedtype Configuration: ManagedDownloaderExtensionConfiguration
                }
            }
            public typealias ManagedBackgroundAssets_DownloadPolicy = ManagedBackgroundAssets.DownloadPolicy
            """
            let once = SwiftInterfaceGen.postProcess(sample, parser: parser)
            let twice = SwiftInterfaceGen.postProcess(once, parser: parser)
            XCTAssertFalse(once.contains("public struct __C_BAContentRequest: Hashable, Codable, Sendable {}"))
            XCTAssertFalse(once.contains("public struct __C_BASizeCalculationMethod: Hashable, Codable, Sendable {}"))
            XCTAssertTrue(once.contains("// @stub-kind: enum ManagedBackgroundAssets.DownloadPolicy"))
            XCTAssertTrue(once.contains("public protocol ManagedDownloaderExtension: BADownloaderExtension where Self.Configuration: ManagedDownloaderExtensionConfiguration {"))
            XCTAssertFalse(once.contains("public struct ManagedDownloaderExtension_ExtensionFoundation"))
            XCTAssertEqual(twice.components(separatedBy: "// @stub-kind: enum ManagedBackgroundAssets.DownloadPolicy").count - 1, 1)
        }

        // _AppIntents_AppKit
        do {
            let parser = Parser()
            parser.defaultModule = "_AppIntents_AppKit"
            let sample = "public struct __C_NSImageSymbolConfiguration: Hashable, Codable, Sendable {}\n"
            let once = SwiftInterfaceGen.postProcess(sample, parser: parser)
            let twice = SwiftInterfaceGen.postProcess(once, parser: parser)
            XCTAssertFalse(once.contains("public struct __C_NSImageSymbolConfiguration: Hashable, Codable, Sendable {}"))
            XCTAssertTrue(once.contains("extension AppIntents.DisplayRepresentation.Image"))
            XCTAssertEqual(twice.components(separatedBy: "extension AppIntents.DisplayRepresentation.Image").count - 1, 1)
        }
    }

    func testBuildStubSource() {
        // Empty / unreferenced module
        XCTAssertEqual(
            SwiftInterfaceGen.buildStubSource(moduleName: "Foo", interfaceCode: ""),
            "// empty stub for Foo\n"
        )
        XCTAssertEqual(
            SwiftInterfaceGen.buildStubSource(moduleName: "Foo", interfaceCode: "import Foundation\npublic struct Bar {}\n"),
            "// empty stub for Foo\n"
        )

        // @stub-kind: enum on nested type
        let idvIface = """
        import CoreIDVShared
        public var x: CoreIDVShared.OpenID4VPRequestEnvelope.ExchangeProtocol { fatalError() }
        // @stub-kind: enum CoreIDVShared.OpenID4VPRequestEnvelope.ExchangeProtocol
        """
        let idvStub = SwiftInterfaceGen.buildStubSource(moduleName: "CoreIDVShared", interfaceCode: idvIface)
        XCTAssertTrue(idvStub.contains("public struct OpenID4VPRequestEnvelope: Hashable, Codable, Sendable {"))
        XCTAssertTrue(idvStub.contains("    public enum ExchangeProtocol: Hashable, Codable, Sendable { case _stub }"))

        // @stub-kind: class on extension target
        let cohIface = """
        import Coherence
        // @stub-kind: class Coherence.CRContext
        extension Coherence.CRContext {
            public static var shared: Coherence.CRContext { fatalError() }
        }
        """
        let cohStub = SwiftInterfaceGen.buildStubSource(moduleName: "Coherence", interfaceCode: cohIface)
        XCTAssertTrue(cohStub.contains("open class CRContext: Hashable, @unchecked Sendable {"))
        XCTAssertTrue(cohStub.contains("public init() {}"))

        // Generic arity, nested types, protocol detection, and extension-declared nested type pruning
        let modIface = """
        import MyMod
        public func f(_ a: any MyMod.Proto, _ b: MyMod.Box<Int, String>.Item) {}
        extension MyMod.Parent {
            public enum Nested { case a }
        }
        public var p: MyMod.Parent.Nested { fatalError() }
        """
        let modStub = SwiftInterfaceGen.buildStubSource(moduleName: "MyMod", interfaceCode: modIface)
        XCTAssertTrue(modStub.contains("public protocol Proto {}"))
        XCTAssertTrue(modStub.contains("public struct Box<A, B>: Hashable, Codable, Sendable {"))
        XCTAssertTrue(modStub.contains("    public struct Item: Hashable, Codable, Sendable {}"))
        XCTAssertTrue(modStub.contains("public struct Parent: Hashable, Codable, Sendable {}"))
        XCTAssertFalse(modStub.contains("Nested"))
    }

    func testExtractMissingModules() {
        XCTAssertEqual(
            SwiftInterfaceGen.extractMissingModules("error: no such module 'Foo'"),
            ["Foo"]
        )
        XCTAssertEqual(
            SwiftInterfaceGen.extractMissingModules("error: missing required modules: 'AppleIntelligenceReporting', 'FeatureFlags'"),
            ["AppleIntelligenceReporting", "FeatureFlags"]
        )
        XCTAssertEqual(
            SwiftInterfaceGen.extractMissingModules("error: missing required module 'ModelManagerServices'"),
            ["ModelManagerServices"]
        )
        XCTAssertEqual(
            SwiftInterfaceGen.extractMissingModules("error: module 'ShaderGraph' is an implementation detail of 'RealityKit'; import 'RealityKit' instead"),
            ["ShaderGraph"]
        )
    }

    func testSwiftUIViewDefinedInFramework() {
        let parser = Parser()
        XCTAssertTrue(parser.isTypeDefinedInFramework(module: "SwiftUI", typeName: "View"))
        XCTAssertTrue(parser.isTypeDefinedInFramework(module: "SwiftUI", typeName: "EnvironmentValues"))
        XCTAssertTrue(parser.isTypeDefinedInFramework(module: "SwiftUI", typeName: "Transaction"))
        XCTAssertTrue(parser.isTypeDefinedInFramework(module: "os", typeName: "Logger"))
    }

    func testGenericPlaceholderExcludesRealTypeNames() {
        XCTAssertTrue(Parser.isGenericPlaceholder("GenericA"))
        XCTAssertTrue(Parser.isGenericPlaceholder("GenericB1"))
        XCTAssertFalse(Parser.isGenericPlaceholder("Generic"))
        XCTAssertFalse(Parser.isGenericPlaceholder("GenericDesktopUsage"))
        XCTAssertFalse(Parser.isGenericPlaceholder("GenericDeviceControlsUsage"))
    }

    func testGenericDesktopUsageEnumCasesPreserved() {
        let parser = Parser()
        let syms: [(mangled: String, demangled: String)] = [
            (
                "_$s7CoreHID8HIDUsageO19GenericDesktopUsageOMn",
                "nominal type descriptor for CoreHID.HIDUsage.GenericDesktopUsage"
            ),
            (
                "_$s7CoreHID8HIDUsageO19GenericDesktopUsageO021dockableDevicePrimaryF2IDyA2EmFWC",
                "enum case for CoreHID.HIDUsage.GenericDesktopUsage.dockableDevicePrimaryUsageID(CoreHID.HIDUsage.GenericDesktopUsage.Type) -> CoreHID.HIDUsage.GenericDesktopUsage"
            ),
            (
                "_$s7CoreHID8HIDUsageO19GenericDesktopUsageO10sensorZoneyA2EmFWC",
                "enum case for CoreHID.HIDUsage.GenericDesktopUsage.sensorZone(CoreHID.HIDUsage.GenericDesktopUsage.Type) -> CoreHID.HIDUsage.GenericDesktopUsage"
            ),
        ]
        for s in syms {
            parser.parse(mangled: s.mangled, demangled: s.demangled, currentModule: "CoreHID")
        }
        let output = parser.generateAll()
        XCTAssertTrue(output.contains("case dockableDevicePrimaryUsageID"), output)
        XCTAssertTrue(output.contains("case sensorZone"), output)
        XCTAssertFalse(output.contains("case _mock"), output)
    }

    func testBuildStubSourceTbdTypeKinds() {
        let iface = """
        import Mod
        public func f(_ d: Mod.CRDecoder, _ v: Mod.CRCodableVersion, _ rv: Mod.ReferenceVisitor) {}
        public var r: Mod.Ref<Int>.ObservableDifference { fatalError() }
        // @stub-kind: struct Mod.OverrideMe
        public var o: Mod.OverrideMe { fatalError() }
        public var dict: [Mod.KeyProto : Int] { [:] }
        public class Sub: Mod.Base {}
        """
        let kinds: [String: String] = [
            "CRDecoder": "class",
            "CRCodableVersion": "enum",
            "ReferenceVisitor": "protocol",
            "Ref": "struct",
            "Ref.ObservableDifference": "enum",
            "OverrideMe": "class",
            "KeyProto": "protocol",
            "Base": "class",
        ]
        let stub = SwiftInterfaceGen.buildStubSource(moduleName: "Mod", interfaceCode: iface, tbdTypeKinds: kinds)
        XCTAssertTrue(stub.contains("open class CRDecoder: Hashable, @unchecked Sendable {"), stub)
        XCTAssertTrue(stub.contains("public enum CRCodableVersion: Hashable, Codable, Sendable { case _stub }"), stub)
        XCTAssertTrue(stub.contains("public protocol ReferenceVisitor {}"), stub)
        XCTAssertTrue(stub.contains("    public enum ObservableDifference: Hashable, Codable, Sendable { case _stub }"), stub)
        XCTAssertTrue(stub.contains("public struct OverrideMe: Hashable, Codable, Sendable {}"), stub)
        XCTAssertTrue(stub.contains("public struct KeyProto: Hashable, Codable, Sendable {}"), stub)
        XCTAssertTrue(stub.contains("open class Base: Hashable, @unchecked Sendable {"), stub)

        let cohKinds = SwiftInterfaceGen.resolveDependencyTypeKinds(moduleName: "Coherence", sdkRoot: ConfigManager.sdkRoot)
        XCTAssertEqual(cohKinds["CRDecoder"], "class")
        XCTAssertEqual(cohKinds["CRCodableVersion"], "enum")
        XCTAssertEqual(cohKinds["ReferenceVisitor"], "protocol")
    }

    func testRlEBaseGenericBoundInference() {
        let parser = Parser()
        parser.defaultModule = "Demo"
        parser.primaryTargetModule = "Demo"
        let syms: [(mangled: String, demangled: String)] = [
            ("_$s4Demo9BaseProtoMp", "protocol descriptor for Demo.BaseProto"),
            ("_$s4Demo12ConcreteTypeVMn", "nominal type descriptor for Demo.ConcreteType"),
            ("_$s4Demo12ConcreteTypeVAA9BaseProtoAAMc", "protocol conformance descriptor for Demo.ConcreteType : Demo.BaseProto in Demo"),
            ("_$s4Demo3BoxVMn", "nominal type descriptor for Demo.Box"),
            ("_$s4Demo3BoxVyACyxGxcfC", "Demo.Box.init(A) -> Demo.Box<A>"),
            ("_$s4Demo3BoxVA2A12ConcreteTypeVRszrlE3fooyyF", "(extension in Demo):Demo.Box< where A == Demo.ConcreteType>.foo() -> ()"),
        ]
        for s in syms {
            parser.parse(mangled: s.mangled, demangled: s.demangled, currentModule: "Demo")
        }
        parser.discoveredGenerics["Demo.Box"] = 1
        parser.modules["Demo"]?.nestedTypes["Box"]?.isGeneric = true
        let out = parser.generateAll()
        XCTAssertTrue(out.contains("public struct Box<A: BaseProto>"), out)
    }

    func testRlEBaseGenericBoundInferenceSkipsWhenAnyUsed() {
        let parser = Parser()
        parser.defaultModule = "Demo"
        parser.primaryTargetModule = "Demo"
        let syms: [(mangled: String, demangled: String)] = [
            ("_$s4Demo9BaseProtoMp", "protocol descriptor for Demo.BaseProto"),
            ("_$s4Demo12ConcreteTypeVMn", "nominal type descriptor for Demo.ConcreteType"),
            ("_$s4Demo12ConcreteTypeVAA9BaseProtoAAMc", "protocol conformance descriptor for Demo.ConcreteType : Demo.BaseProto in Demo"),
            ("_$s4Demo3BoxVMn", "nominal type descriptor for Demo.Box"),
            ("_$s4Demo3BoxVyACyxGxcfC", "Demo.Box.init(A) -> Demo.Box<A>"),
            ("_$s4Demo3BoxVA2A12ConcreteTypeVRszrlE3fooyyF", "(extension in Demo):Demo.Box< where A == Demo.ConcreteType>.foo() -> ()"),
            ("_$s4Demo6useAnyyyAA3BoxVyypGF", "Demo.useAny(Demo.Box<Any>) -> ()"),
        ]
        for s in syms {
            parser.parse(mangled: s.mangled, demangled: s.demangled, currentModule: "Demo")
        }
        parser.discoveredGenerics["Demo.Box"] = 1
        parser.modules["Demo"]?.nestedTypes["Box"]?.isGeneric = true
        let out = parser.generateAll()
        XCTAssertTrue(out.contains("public struct Box<A>"), out)
        XCTAssertFalse(out.contains("public struct Box<A: BaseProto>"), out)
    }

    func testRlEInferenceDoesNotCanonicalizeExplicitExtensionConstraint() {
        let parser = Parser()
        parser.defaultModule = "Demo"
        parser.primaryTargetModule = "Demo"
        let syms: [(mangled: String, demangled: String)] = [
            ("_$s4Demo4ViewMp", "protocol descriptor for Demo.View"),
            ("_$s4Demo3TabVMn", "nominal type descriptor for Demo.Tab"),
            ("_$s4Demo3TabVyACyxq_GxcfC", "Demo.Tab.init(A) -> Demo.Tab<A, B>"),
            ("_$s4Demo3TabVAASHRzAA4ViewR_rlE4bodyyF", "(extension in Demo):Demo.Tab< where A: Swift.Hashable, B: Demo.View>.body() -> ()"),
        ]
        for s in syms {
            parser.parse(mangled: s.mangled, demangled: s.demangled, currentModule: "Demo")
        }
        parser.discoveredGenerics["Demo.Tab"] = 2
        parser.modules["Demo"]?.nestedTypes["Tab"]?.isGeneric = true
        let out = parser.generateAll()
        XCTAssertTrue(out.contains("public struct Tab<A, B>"), out)
        let headerPart = out.components(separatedBy: "extension ")[0]
        XCTAssertFalse(headerPart.contains("B: View"), headerPart)
    }

    func testPostProcessStoreKitDropsFixedLayoutOnPublishedObservers() {
        let input = """
        @_fixed_layout final public class CollectionObserver: Combine.ObservableObject, @unchecked Sendable {
            public final var _proj_storage: Published<[StoreProductManager.CollectionObserver.Storage]>.Publisher { get { fatalError() } }
            public final var storage: [StoreProductManager.CollectionObserver.Storage] { get { return [] } }
            public final var _proj_error: Published<Error?>.Publisher { get { fatalError() } }
            public final var error: Error? { get { return nil } }
        }
        @_fixed_layout final public class SingleObserver: Combine.ObservableObject, @unchecked Sendable {
            public final var _proj_state: Published<SingleObserver.Storage>.Publisher { get { fatalError() } }
            public final var state: SingleObserver.Storage { get { fatalError() } }
        }
        @_fixed_layout final public class SubscriptionGroupObserver: Combine.ObservableObject, @unchecked Sendable {
            public final var _proj_state: Published<SubscriptionGroupObserver.Storage>.Publisher { get { fatalError() } }
            public final var state: SubscriptionGroupObserver.Storage { get { fatalError() } }
        }
        """
        let parser = Parser()
        let once = SwiftInterfaceGen.postProcessStoreKit(input, parser: parser)
        XCTAssertFalse(once.contains("@_fixed_layout final public class CollectionObserver:"))
        XCTAssertFalse(once.contains("@_fixed_layout final public class SingleObserver:"))
        XCTAssertFalse(once.contains("@_fixed_layout final public class SubscriptionGroupObserver:"))
        XCTAssertTrue(once.contains("final public class CollectionObserver:"))
        XCTAssertTrue(once.contains("final public class SingleObserver:"))
        XCTAssertTrue(once.contains("final public class SubscriptionGroupObserver:"))
        XCTAssertTrue(once.contains("@Published public final private(set) var storage: [StoreProductManager.CollectionObserver.Storage] = []"))
        XCTAssertTrue(once.contains("@Published public final private(set) var error: Error? = nil"))
        XCTAssertTrue(once.contains("@Published public final private(set) var state: SingleObserver.Storage = .loading"))
        XCTAssertTrue(once.contains("@Published public final private(set) var state: SubscriptionGroupObserver.Storage = .loading"))
        let twice = SwiftInterfaceGen.postProcessStoreKit(once, parser: parser)
        // Verify the observer declarations remain stable and idempotent.
        XCTAssertFalse(twice.contains("@_fixed_layout"))
        XCTAssertEqual(
            once.components(separatedBy: "@Published public final private(set) var ").count,
            twice.components(separatedBy: "@Published public final private(set) var ").count)
    }

    func testPostProcessSwiftUICoreReplacesArrangementOpaqueMakeBody() {
        let input = """
        public struct AutomaticArrangementViewStyle: ArrangementViewStyle {
            public init() { fatalError() }
            public func makeBody(configuration: ArrangementViewStyleConfiguration) -> some View { fatalError() }
            public func makeBody(configuration: ArrangementViewStyleConfiguration) -> Any { fatalError() }
        }
        public struct SplitArrangedViewsStyle_v0: ArrangedViewsStyle_v0 {
            public func makeBody(configuration: ArrangedViewsStyleConfiguration_v0) -> some View { fatalError() }
            public func makeBody(configuration: ArrangedViewsStyleConfiguration_v0) -> Any { fatalError() }
        }
        """
        let parser = Parser()
        let once = SwiftInterfaceGen.postProcessSwiftUICore(input, parser: parser)
        XCTAssertFalse(once.contains("-> Any { fatalError() }"))
        XCTAssertFalse(once.contains("-> some View { fatalError() }"))
        XCTAssertTrue(once.contains("public func makeBody(configuration: ArrangementViewStyleConfiguration) -> EmptyView { fatalError() }"))
        XCTAssertTrue(once.contains("public func makeBody(configuration: ArrangedViewsStyleConfiguration_v0) -> EmptyView { fatalError() }"))
        let twice = SwiftInterfaceGen.postProcessSwiftUICore(once, parser: parser)
        XCTAssertEqual(once, twice)
    }

    func testPostProcessSwiftUIAvoidsSwiftUICoreSILCollisions() {
        let input = """
        public enum RoundedCornerStyle {
            case _mock
        }
        public enum ScrollPhase {
            case _mock
        }
        public enum Axis {
            case _mock
            public struct Set {}
        }
        public struct Angle {}
        """
        let parser = Parser()
        let once = SwiftInterfaceGen.postProcessSwiftUI(input, parser: parser)
        XCTAssertTrue(once.contains("protocol _SwiftUI_AngleComparable: Comparable {}"))
        XCTAssertTrue(once.contains("extension Angle: _SwiftUI_AngleComparable {}"))
        XCTAssertFalse(once.contains("extension Angle: Comparable"))
        XCTAssertTrue(once.contains("public enum RoundedCornerStyle {\n    case _mock(Never)\n"))
        XCTAssertTrue(once.contains("public enum ScrollPhase {\n    case _mock(Never)\n"))
        XCTAssertTrue(once.contains("public enum Axis {\n    case _mock(Never)\n"))
        let twice = SwiftInterfaceGen.postProcessSwiftUI(once, parser: parser)
        XCTAssertEqual(once, twice)
    }

    func testCheckedContinuationInfersErrorBoundOnGenericParam() {
        let parser = Parser()
        parser.defaultModule = "Demo"
        parser.primaryTargetModule = "Demo"
        let syms: [(mangled: String, demangled: String)] = [
            ("_$s4Demo12SingleResumeCMn", "nominal type descriptor for Demo.SingleResume"),
            ("_$s4Demo12SingleResumeCyACyxq_GScCyxq_GcfC", "Demo.SingleResume.init(Swift.CheckedContinuation<A, B>) -> Demo.SingleResume<A, B>"),
            ("_$s4Demo10CustomWrapVMn", "nominal type descriptor for Demo.CustomWrap"),
            ("_$s4Demo10CustomWrapVyACyxq_GAA8MyResultOyxq_GcfC", "Demo.CustomWrap.init(Demo.MyResult<A, B>) -> Demo.CustomWrap<A, B>"),
            ("_$s4Demo8MyResultOMn", "nominal type descriptor for Demo.MyResult"),
        ]
        for s in syms {
            parser.parse(mangled: s.mangled, demangled: s.demangled, currentModule: "Demo")
        }
        parser.discoveredGenerics["Demo.SingleResume"] = 2
        parser.modules["Demo"]?.nestedTypes["SingleResume"]?.isGeneric = true
        parser.discoveredGenerics["Demo.CustomWrap"] = 2
        parser.modules["Demo"]?.nestedTypes["CustomWrap"]?.isGeneric = true
        parser.discoveredGenerics["Demo.MyResult"] = 2
        parser.modules["Demo"]?.nestedTypes["MyResult"]?.isGeneric = true
        let out = parser.generateAll()
        XCTAssertTrue(
            out.contains("class SingleResume<A, B: Swift.Error>") || out.contains("class SingleResume<A, B: Error>"),
            out)
        XCTAssertTrue(out.contains("struct CustomWrap<A, B>"), out)
        XCTAssertFalse(out.contains("struct CustomWrap<A, B: Swift.Error>"), out)
        XCTAssertFalse(out.contains("struct CustomWrap<A, B: Error>"), out)
    }

    func testContentStateInfersActivityAttributesBound() {
        let parser = Parser()
        parser.defaultModule = "Demo"
        parser.primaryTargetModule = "Demo"
        parser.referencedModules.insert("ActivityKit")
        let syms: [(mangled: String, demangled: String)] = [
            ("_$s4Demo16ActivityObserverCMn", "nominal type descriptor for Demo.ActivityObserver"),
            ("_$s4Demo16ActivityObserverC12contentState07ContentF0QzSgvg", "Demo.ActivityObserver.contentState.getter : A.ContentState?"),
        ]
        for s in syms {
            parser.parse(mangled: s.mangled, demangled: s.demangled, currentModule: "Demo")
        }
        parser.discoveredGenerics["Demo.ActivityObserver"] = 1
        parser.modules["Demo"]?.nestedTypes["ActivityObserver"]?.isGeneric = true
        let out = parser.generateAll()
        XCTAssertTrue(out.contains("ActivityObserver<A: ActivityKit.ActivityAttributes>"), out)
        XCTAssertTrue(out.contains("A.ContentState?"), out)
    }

    func testSimplifyTypeStripsCQualifierForQosClassT() {
        let parser = Parser()
        XCTAssertEqual(parser.simplifyType("__C.qos_class_t"), "qos_class_t")
        XCTAssertEqual(parser.simplifyType("__C.ccec_cp"), "__C.ccec_cp")
    }

    func testPostProcessHealthKitAlwaysEmitsSendableForHKCurrentActivityCacheQueryResult() {
        let input = """
        public struct HKCurrentActivityCacheQueryDescriptor {
            public func results(for: HKHealthStore) -> some Sendable & AsyncSequence { AsyncStream<HKCurrentActivityCacheQueryResult> { _ in } }
        }
        """
        let parser = Parser()
        let once = SwiftInterfaceGen.postProcessHealthKitPart1(input, parser: parser)
        XCTAssertTrue(once.contains("extension HKCurrentActivityCacheQueryResult: @unchecked Sendable {}"), once)
        let twice = SwiftInterfaceGen.postProcessHealthKitPart1(once, parser: parser)
        XCTAssertEqual(
            once.components(separatedBy: "extension HKCurrentActivityCacheQueryResult:").count,
            twice.components(separatedBy: "extension HKCurrentActivityCacheQueryResult:").count)
    }

    func testExternalExtensionSynthesisSkipsSelfRoot() {
        let parser = Parser()
        parser.defaultModule = "Demo"
        parser.primaryTargetModule = "Demo"
        let syms: [(mangled: String, demangled: String)] = [
            ("_$s4Demo23CustomAttachmentContentMp", "protocol descriptor for Demo.CustomAttachmentContent"),
            ("_$s4Demo23CustomAttachmentContentP24transcriptRepresentation0eF0QzvgTq", "method descriptor for Demo.CustomAttachmentContent.transcriptRepresentation.getter : A.TranscriptRepresentation"),
            ("_$s4Demo23CustomAttachmentContentPA2A012SelfWrappingD0VRszrlE3fooyyF", "(extension in Demo):Demo.CustomAttachmentContent< where A == Self.TranscriptRepresentation>.foo() -> ()"),
        ]
        for s in syms {
            parser.parse(mangled: s.mangled, demangled: s.demangled, currentModule: "Demo")
        }
        let out = parser.generateAll()
        XCTAssertFalse(out.contains("extension Self.TranscriptRepresentation"), out)
    }

    func testPostProcessSwiftUICoreXcode27_1CompatibilityFixes() {
        let input = """
        public struct AccessibilityActionReference<A>: Equatable, AccessibilityActionHandler {
            public var action: Any { get { fatalError() } }
        }
        public struct AccessibilitySliderValue: Codable, Equatable, AccessibilityValue, AccessibilityValueByProxy {
            public var value: Any { get { fatalError() } }
            public var base: Any { get { fatalError() } }
        }
        public struct ResolvableProgress: Codable, CustomDebugStringConvertible, Hashable, TimelineSchedule {
            public var schedule: Any? { get { return nil } }
        }
        public struct GestureDescriptor {
            public static let typeCache: Mutex<[ObjectIdentifier : TupleTypeDescription<GestureDescriptor>]>
        }
        public struct ResolvedGradient {
            public var cgGradient: CGGradientRef? { get { return nil } }
        }
        public struct TraceHelper {
            public static func getNextTraceID(id: Atomic<UInt32>) -> UInt32 { fatalError() }
        }
        public protocol VariablePrecisionDiscreteFormatStyle: Foundation.DiscreteFormatStyle {
            var precisionTransition: TimeDataFormatting.FormatTransition<Any> { get }
        }
        public struct _InsetPreferenceModifier<each A, B>: ViewModifier {
            public init(transform: @escaping (repeat Any) -> B, edge: Edge, regions: SafeAreaRegions) { fatalError() }
            public static func _makeView(modifier: _GraphValue<_InsetPreferenceModifier<A, B>>) {}
        }
        public struct _GeometryActionModifier<A>: GeometryActionProvider, ViewModifier {
            public func value(geometry: GeometryProxy) -> Any { fatalError() }
            public func value(geometry: GeometryProxy) -> A { fatalError() }
        }
        public struct EqualWidthSwipeActionsLayout: Animatable, Layout {
            public var animatableData: Any { get { fatalError() } set {} }
            public func updateCache(_ arg1: inout Any, subviews: LayoutSubviews) -> () {}
            public func spacing(subviews: LayoutSubviews, cache: inout Any) -> ViewSpacing { fatalError() }
            public func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Any) -> CGSize { fatalError() }
            public func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Cache) -> CGSize { fatalError() }
        }
        public struct _ResolvedCompositeAppearance: _ResolvedAppearance {
            public func asset<GenericA>(for: GenericA) -> Any? where GenericA: AppearanceAssetKey { fatalError() }
        }
        """
        let parser = Parser()
        let once = SwiftInterfaceGen.postProcessSwiftUICore(input, parser: parser)
        XCTAssertTrue(once.contains("CGGradient?"), once)
        XCTAssertFalse(once.contains("CGGradientRef"), once)
        XCTAssertTrue(once.contains("id: borrowing Atomic<UInt32>"), once)
        XCTAssertTrue(once.contains("var precisionTransition: TimeDataFormatting.FormatTransition<Self.FormatInput> { get }"), once)
        XCTAssertTrue(once.contains("init(transform: @escaping (repeat each A) -> B, edge: Edge,"), once)
        XCTAssertTrue(once.contains("_InsetPreferenceModifier<repeat each A, B>"), once)
        XCTAssertTrue(once.contains("public struct _GeometryActionModifier<A: Equatable>: GeometryActionProvider,"), once)
        XCTAssertEqual(once.components(separatedBy: "public func value(geometry: GeometryProxy) -> A { fatalError() }").count - 1, 1, once)
        XCTAssertFalse(once.contains("public func value(geometry: GeometryProxy) -> Any"), once)
        XCTAssertTrue(once.contains("public func updateCache(_ arg1: inout Cache, subviews: LayoutSubviews) -> () {}"), once)
        XCTAssertTrue(once.contains("public func spacing(subviews: LayoutSubviews, cache: inout Cache) -> ViewSpacing { fatalError() }"), once)
        XCTAssertTrue(once.contains("explicitAlignment(of: VerticalAlignment, in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Self.Cache)"), once)
        XCTAssertEqual(once.components(separatedBy: "public func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Cache) -> CGSize { fatalError() }").count - 1, 1, once)
        XCTAssertFalse(once.contains("cache: inout Any"), once)
        XCTAssertFalse(once.contains("public var animatableData: Any"), once)
        XCTAssertTrue(once.contains("public struct AccessibilityActionReference<A: AccessibilityAction>: Equatable, AccessibilityActionHandler {"), once)
        XCTAssertTrue(once.contains("public typealias Base = AccessibilityEmptyValue"), once)
        XCTAssertTrue(once.contains("public typealias Schedule = _StubTimelineSchedule"), once)
        XCTAssertTrue(once.contains("TupleTypeDescription<GestureDescriptor>]> = Mutex([:])"), once)
        XCTAssertTrue(once.contains("-> GenericA.AssetType? where GenericA: AppearanceAssetKey { nil }"), once)
        XCTAssertTrue(once.contains("public func isEqual(to: _ResolvedCompositeAppearance) -> Swift.Bool { fatalError() }"), once)
        let twice = SwiftInterfaceGen.postProcessSwiftUICore(once, parser: parser)
        XCTAssertEqual(once, twice)
    }

    func testConstrainedExtensionNestedTypeEmittedInExtension() {
        let parser = Parser()
        parser.defaultModule = "DemoMod"
        parser.primaryTargetModule = "DemoMod"
        let mod = TypeNode(name: "DemoMod")
        parser.modules["DemoMod"] = mod

        let parent = TypeNode(name: "Sampled")
        parent.kind = "struct"
        parent.isGeneric = true
        parent.parent = mod
        mod.nestedTypes["Sampled"] = parent
        parser.discoveredGenerics["DemoMod.Sampled"] = 1

        let nested = TypeNode(name: "Options")
        nested.kind = "struct"
        nested.enclosingExtensionConstraint = "where A == Int"
        nested.parent = parent
        parent.nestedTypes["Options"] = nested

        let body = parent.generateCode(indent: "", parser: parser)
        XCTAssertFalse(body.contains("struct Options"), body)

        let ext = parent.generateExtensions(defaultModule: "DemoMod", parser: parser)
        XCTAssertTrue(ext.contains("extension Sampled where A == Int {\n    public struct Options {"), ext)
    }

    func testDynamicProtocolAssocTypePreservedInWhereClause() {
        let parser = Parser()
        parser.defaultModule = "DemoMod"
        parser.primaryTargetModule = "DemoMod"
        let mod = TypeNode(name: "DemoMod")
        parser.modules["DemoMod"] = mod

        let keyProto = TypeNode(name: "AnnotationKey")
        keyProto.kind = "protocol"
        keyProto.members["Value"] = .associatedType("associatedtype Value")
        mod.nestedTypes["AnnotationKey"] = keyProto

        let store = TypeNode(name: "Store")
        store.kind = "struct"
        store.parent = mod
        store.members["annotation(_:forKey:)"] = .method(
            name: "annotation",
            signature: "annotation<A>(forKey: A.Type) -> A.Value where A: AnnotationKey",
            isStatic: false
        )
        mod.nestedTypes["Store"] = store

        let code = store.generateCode(indent: "", parser: parser)
        XCTAssertTrue(code.contains("-> GenericA.Value where GenericA: AnnotationKey"), code)
    }

    func testPropertyWrapperSynthesisForPublishedAndTaskLocal() {
        let parser = Parser()
        parser.defaultModule = "DemoMod"
        parser.primaryTargetModule = "DemoMod"
        let mod = TypeNode(name: "DemoMod")
        parser.modules["DemoMod"] = mod

        let cls = TypeNode(name: "SessionController")
        cls.kind = "class"
        cls.parent = mod
        cls.members["init()"] = .initializer("init()")
        cls.members["share"] = .property(name: "share", type: "String", isReadOnly: false, isStatic: false)
        cls.members["$share"] = .property(name: "$share", type: "Combine.Published<String>.Publisher", isReadOnly: false, isStatic: false)
        cls.members["static flag"] = .property(name: "flag", type: "Bool", isReadOnly: true, isStatic: true)
        cls.members["static $flag"] = .property(name: "$flag", type: "Swift.TaskLocal<Bool>", isReadOnly: true, isStatic: true)
        mod.nestedTypes["SessionController"] = cls

        let code = cls.generateCode(indent: "", parser: parser)
        XCTAssertFalse(code.contains("@_fixed_layout "), code)
        XCTAssertTrue(code.contains("@Combine.Published public var share: String"), code)
        XCTAssertTrue(code.contains("@TaskLocal public static var flag: Bool = false"), code)
        XCTAssertFalse(code.contains("var $share"), code)
        XCTAssertFalse(code.contains("var $flag"), code)
    }
}
