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
