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
}
