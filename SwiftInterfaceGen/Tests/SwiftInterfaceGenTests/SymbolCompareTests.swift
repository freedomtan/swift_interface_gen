import XCTest
@testable import SwiftInterfaceGen

final class SymbolCompareTests: XCTestCase {
    func testExtractMissingModulesSingle() {
        let text = "error: no such module 'FeatureFlags'"
        XCTAssertEqual(SwiftInterfaceGen.extractMissingModules(text), ["FeatureFlags"])
    }

    func testExtractMissingModulesMultipleAndDuplicates() {
        let text = """
        error: no such module 'FeatureFlags'
        note: did you mean 'FeatureFlags'?
        error: no such module 'CoreAICompiler'
        """
        XCTAssertEqual(
            SwiftInterfaceGen.extractMissingModules(text),
            ["FeatureFlags", "CoreAICompiler"])
    }

    func testExtractMissingModulesNone() {
        XCTAssertEqual(SwiftInterfaceGen.extractMissingModules("no errors here"), [])
    }
}
