import XCTest
@testable import SwiftInterfaceGen

final class RenderEnrichedTypeTests: XCTestCase {
    func testPruneSelfDeclaredExtensionTypesRemovesExactMatch() {
        let root = TypeNode(name: "Foo")
        root.nestedTypes["Bar"] = TypeNode(name: "Bar")
        root.nestedTypes["Baz"] = TypeNode(name: "Baz")

        SwiftInterfaceGen.pruneSelfDeclaredExtensionTypes(
            root, pathSoFar: "Foo", selfDeclaredExtensionTypes: ["Foo.Bar"])

        XCTAssertNil(root.nestedTypes["Bar"])
        XCTAssertNotNil(root.nestedTypes["Baz"])
    }

    func testPruneSelfDeclaredExtensionTypesRemovesNestedDescendant() {
        let root = TypeNode(name: "Foo")
        let bar = TypeNode(name: "Bar")
        bar.nestedTypes["Baz"] = TypeNode(name: "Baz")
        root.nestedTypes["Bar"] = bar

        // A self-declared type one level deeper than "Bar" prunes only that descendant,
        // leaving "Bar" itself in place (matches hasPrefix($0 + ".") in the implementation).
        SwiftInterfaceGen.pruneSelfDeclaredExtensionTypes(
            root, pathSoFar: "Foo", selfDeclaredExtensionTypes: ["Foo.Bar.Baz"])

        XCTAssertNotNil(root.nestedTypes["Bar"])
        XCTAssertNil(root.nestedTypes["Bar"]?.nestedTypes["Baz"])
    }

    func testPruneSelfDeclaredExtensionTypesNoMatchLeavesTreeUnchanged() {
        let root = TypeNode(name: "Foo")
        root.nestedTypes["Bar"] = TypeNode(name: "Bar")

        SwiftInterfaceGen.pruneSelfDeclaredExtensionTypes(
            root, pathSoFar: "Foo", selfDeclaredExtensionTypes: ["Unrelated.Type"])

        XCTAssertNotNil(root.nestedTypes["Bar"])
    }
}

final class SynthesizedErrorStructTests: XCTestCase {
    func testPrefixedFormBecomesErrorStruct() {
        XCTAssertEqual(
            SwiftInterfaceGen.replaceSynthesizedErrorStructs(
                "public var error: __C_Synthesized.related decl 'e' for CKErrorCode? { get }"),
            "public var error: CKError? { get }")
    }

    func testMultipleOccurrencesAndContainers() {
        XCTAssertEqual(
            SwiftInterfaceGen.replaceSynthesizedErrorStructs(
                "[ID : __C_Synthesized.related decl 'e' for CKErrorCode] and __C.Synthesized.related decl 'e' for CKErrorCode"),
            "[ID : CKError] and CKError")
    }

    func testNonErrorCodeEnumIsLeftAlone() {
        let s = "x: __C_Synthesized.related decl 'e' for SomethingElse"
        XCTAssertEqual(SwiftInterfaceGen.replaceSynthesizedErrorStructs(s), s)
    }
}

final class PrivateDiscriminatorTests: XCTestCase {
    func testPrivateMemberNameKeepsOnlyTheIdentifier() {
        XCTAssertEqual(
            SwiftInterfaceGen.stripPrivateDiscriminators(
                "public final var (subscribingCancellables in _EFAC6FDC2CBBF5ADEF935F3F49BB2218): Set<AnyCancellable> { get }"),
            "public final var subscribingCancellables: Set<AnyCancellable> { get }")
    }

    func testOtherParenthesisedTextIsUntouched() {
        let s = "func f(x: (a in _short), (extension in Foo)) -> (Int, Int)"
        XCTAssertEqual(SwiftInterfaceGen.stripPrivateDiscriminators(s), s)
    }

    func testCodeWithoutMarkerReturnedAsIs() {
        XCTAssertEqual(SwiftInterfaceGen.stripPrivateDiscriminators("public struct A {}"), "public struct A {}")
    }
}

final class DollarMemberTests: XCTestCase {
    func testDollarPrefixedDiscriminatorNameKeepsDollarAndThenIsDropped() {
        let line = "    public final var ($topic in _EFAC6FDC2CBBF5ADEF935F3F49BB2218): Subject<Int, Never> { get { fatalError() } }"
        XCTAssertEqual(SwiftInterfaceGen.stripPrivateDiscriminators(line),
                       "    public final var $topic: Subject<Int, Never> { get { fatalError() } }")
        XCTAssertEqual(SwiftInterfaceGen.dropDollarPrefixedMembers(
            "a\n    public final var $topic: Subject<Int, Never> { get { fatalError() } }\nb"), "a\nb")
    }

    func testMultiLineDollarDeclarationAndNormalVarsAreKept() {
        let s = "    public var $x: Int {\n        get { 1 }\n    }\n    public var topic: Int { get { 1 } }"
        XCTAssertEqual(SwiftInterfaceGen.dropDollarPrefixedMembers(s), s)
    }
}
