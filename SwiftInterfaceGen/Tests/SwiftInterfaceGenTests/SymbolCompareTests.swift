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

    func testParseNmMachOLinkage() {
        let nmOutput = """
        0000000000082960 (__TEXT,__text) external _$s3Foo3ext
        0000000000082970 (__TEXT,__text) weak external _$s3Foo4weak
        0000000000051a50 (__TEXT,__text) non-external (was a private external) _$s3Foo4priv
        0000000000037b4c (__TEXT,__text) non-external _$s3Foo3locTW
                         (undefined) external _$s10Foundation3Bar (from Foundation)
                         (undefined) external _OBJC_CLASS_$_NSColor (dynamically looked up)
        """
        let linkage = SwiftInterfaceGen.parseNmMachOLinkage(nmOutput)
        XCTAssertEqual(linkage.exportable, ["_$s3Foo3ext", "_$s3Foo4weak", "_$s3Foo4priv"])
        XCTAssertEqual(linkage.trueLocal, ["_$s3Foo3locTW"])
        XCTAssertEqual(linkage.undefined, ["_$s10Foundation3Bar", "_OBJC_CLASS_$_NSColor"])
    }

    func testPartitionSelfAlignMissingSymbols() {
        let expected = [
            "_$s3Foo3ext",
            "_$s3Foo4priv",
            "_$s3Foo3baz",
            "_$s3Foo3locTW",
            "_OBJC_CLASS_$_NSColor",
            "$s3Foo3baz", // duplicate without leading underscore
        ]
        let linkage = SwiftInterfaceGen.DylibSymbolLinkage(
            exportable: ["_$s3Foo3ext", "_$s3Foo4priv"],
            trueLocal: ["_$s3Foo3locTW"],
            undefined: ["_OBJC_CLASS_$_NSColor"]
        )

        let result = SwiftInterfaceGen.partitionSelfAlignMissingSymbols(
            expectedSymbols: expected,
            linkage: linkage
        )

        XCTAssertEqual(result.inline, ["_$s3Foo3baz"])
        XCTAssertEqual(result.sidecar, ["_$s3Foo3locTW", "_OBJC_CLASS_$_NSColor"])
    }
}
