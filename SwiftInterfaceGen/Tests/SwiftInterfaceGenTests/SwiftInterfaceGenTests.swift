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
}
