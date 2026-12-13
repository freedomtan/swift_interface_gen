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
}
