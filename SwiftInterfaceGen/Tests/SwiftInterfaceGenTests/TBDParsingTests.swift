import XCTest
@testable import SwiftInterfaceGen

final class TBDParsingTests: XCTestCase {
    func testExtractSymbolsFiltersToKnownPrefixes() {
        let tbd = """
        symbols: [ _$s12ModelCatalog7UseCaseV, _OBJC_CLASS_$_Foo, _OBJC_METACLASS_$_Foo,
                   _OBJC_IVAR_$_Foo._bar, _not_a_tracked_symbol, plainIdentifier ]
        """
        let symbols = SwiftInterfaceGen.extractSymbols(from: tbd)
        XCTAssertEqual(Set(symbols), [
            "_$s12ModelCatalog7UseCaseV",
            "_OBJC_CLASS_$_Foo",
            "_OBJC_METACLASS_$_Foo",
            "_OBJC_IVAR_$_Foo", // trailing ._bar isn't part of the identifier token
        ])
    }

    func testExtractSymbolsSkipsLdPreviousMetadata() {
        // A "$s..." symbol immediately preceded by another "$" (as inside a
        // "$ld$previous$...$_$sFoo$..." linker-compat line) is old-ABI metadata, not a real export.
        let tbd = "$ld$previous$/usr/lib/foo$1$10.0$11.0$_$sFoo$"
        XCTAssertEqual(SwiftInterfaceGen.extractSymbols(from: tbd), [])
    }

    func testExtractObjcClassesFlowSequence() {
        let tbd = "objc-classes: [ Foo, Bar, _TtCFooBar ]\n"
        XCTAssertEqual(SwiftInterfaceGen.extractObjcClasses(from: tbd), ["Bar", "Foo", "_TtCFooBar"])
    }

    func testExtractObjcClassesBlockSequence() {
        let tbd = """
        objc-classes:
          - Foo
          - Bar
        other-key: value
        """
        XCTAssertEqual(SwiftInterfaceGen.extractObjcClasses(from: tbd), ["Bar", "Foo"])
    }

    func testExtractReexportedLibraries() {
        let tbd = "reexported-libraries: [ '/usr/lib/swift/libswiftFoo.dylib', \"/usr/lib/swift/libswiftBar.dylib\" ]"
        XCTAssertEqual(
            SwiftInterfaceGen.extractReexportedLibraries(from: tbd),
            ["/usr/lib/swift/libswiftFoo.dylib", "/usr/lib/swift/libswiftBar.dylib"])
    }

    func testExtractReexportedLibrariesAbsentKey() {
        XCTAssertEqual(SwiftInterfaceGen.extractReexportedLibraries(from: "install-name: Foo"), [])
    }
}
