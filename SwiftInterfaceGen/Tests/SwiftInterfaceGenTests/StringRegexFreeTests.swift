import XCTest
@testable import SwiftInterfaceGen

final class StringRegexFreeTests: XCTestCase {
    func testStrippingOperatorFixityMarkers() {
        XCTAssertEqual("== infix".strippingOperatorFixityMarkers(), "==")
        XCTAssertEqual("- prefix".strippingOperatorFixityMarkers(), "-")
        XCTAssertEqual("! postfix".strippingOperatorFixityMarkers(), "!")
        XCTAssertEqual("plain".strippingOperatorFixityMarkers(), "plain")
    }

    func testSplitOnChar() {
        XCTAssertEqual("a.b.c".splitOnChar("."), ["a", "b", "c"])
        XCTAssertEqual("".splitOnChar("."), [""])
        XCTAssertEqual(".a.".splitOnChar("."), ["", "a", ""])
        XCTAssertEqual("noseparator".splitOnChar("."), ["noseparator"])
    }

    func testStripLongNumbers() {
        // Sequences of 5+ consecutive digits are removed only when not followed by an identifier
        // char (isLetter or "_"), preserving real names like ISO18013MobileDocumentRequest while
        // still stripping trailing demangler-injected numeric suffixes.
        XCTAssertEqual("abc12345def".stripLongNumbers(), "abc12345def")
        XCTAssertEqual("ISO18013MobileDocumentRequest".stripLongNumbers(), "ISO18013MobileDocumentRequest")
        XCTAssertEqual("Bool12345".stripLongNumbers(), "Bool")
        XCTAssertEqual("abc12345)".stripLongNumbers(), "abc)")
        XCTAssertEqual("abc1234def".stripLongNumbers(), "abc1234def")
        XCTAssertEqual("v1.2.3".stripLongNumbers(), "v1.2.3")
        XCTAssertEqual("123456789".stripLongNumbers(), "")
    }

    func testReplaceWordWholeWordOnly() {
        XCTAssertEqual("A B".replaceWord("A", with: "X"), "X B")
        // Must not touch "AB" since "A" doesn't occur as a standalone word there.
        XCTAssertEqual("AB".replaceWord("A", with: "X"), "AB")
        XCTAssertEqual("A.B".replaceWord("A", with: "X", allowFollowedByDot: false), "A.B")
        XCTAssertEqual("A.B".replaceWord("A", with: "X", allowFollowedByDot: true), "X.B")
    }

    func testContainsWord() {
        XCTAssertTrue("static variable".containsWord("variable"))
        XCTAssertFalse("variableBindings".containsWord("variable"))
        XCTAssertFalse("myVariableName".containsWord("Variable"))
        XCTAssertTrue("myVariableName".containsWord("myVariableName"))
    }

    func testReplaceWordDot() {
        // \bword\. -> replacement (consumes the dot too)
        XCTAssertEqual("Foo.bar".replaceWordDot("Foo", with: "Self"), "Selfbar")
        XCTAssertEqual("prefixFoo.bar".replaceWordDot("Foo", with: "Self"), "prefixFoo.bar")
    }

    func testReplaceDotWord() {
        // \.word\b -> replacement (consumes the dot too)
        XCTAssertEqual("Foo.bar".replaceDotWord(word: "bar", replacement: "Self"), "FooSelf")
        XCTAssertEqual("Foo.barBaz".replaceDotWord(word: "bar", replacement: "Self"), "Foo.barBaz")
    }

    func testReplaceTrailingDigitsAfterParen() {
        XCTAssertEqual("foo()123".replaceTrailingDigitsAfterParen(), "foo()")
        XCTAssertEqual("foo()".replaceTrailingDigitsAfterParen(), "foo()")
        XCTAssertEqual("foo()1 bar()2".replaceTrailingDigitsAfterParen(), "foo() bar()")
    }

    func testStripModuleBeforeSubscriptOrGeneric() {
        XCTAssertEqual("Module.[Int]".stripModuleBeforeSubscriptOrGeneric(), "[Int]")
        XCTAssertEqual("Module.<Int>".stripModuleBeforeSubscriptOrGeneric(), "<Int>")
        XCTAssertEqual("[Int]".stripModuleBeforeSubscriptOrGeneric(), "[Int]")
    }

    func testStripParenthesesAroundAsyncThrows() {
        XCTAssertEqual("foo() (async throws)".stripParenthesesAroundAsyncThrows(), "foo() async throws")
        XCTAssertEqual("foo() (async)".stripParenthesesAroundAsyncThrows(), "foo() async")
        XCTAssertEqual("foo() (throws)".stripParenthesesAroundAsyncThrows(), "foo() throws")
        XCTAssertEqual("foo() async throws".stripParenthesesAroundAsyncThrows(), "foo() async throws")
    }

    func testStripExtensionInNamespacePrefix() {
        XCTAssertEqual(
            "(extension in Foundation):Foundation.URL".stripExtensionInNamespacePrefix(),
            "Foundation.URL")
        XCTAssertEqual("Foundation.URL".stripExtensionInNamespacePrefix(), "Foundation.URL")
    }

    func testReplaceExtensionSubsigWithAny() {
        XCTAssertEqual(
            "func f(x: (extension in Foo))".replaceExtensionSubsigWithAny(),
            "func f(x: Any)")
    }

    func testReplaceSequenceRef() {
        XCTAssertEqual("Sequence<Int>".replaceSequenceRef(), "Sequence")
        XCTAssertEqual("Sequence<Array<Int>>".replaceSequenceRef(), "Sequence")
        XCTAssertEqual("Array<Int>".replaceSequenceRef(), "Array<Int>")
    }

    func testHasGenericPlaceholderInBrackets() {
        XCTAssertTrue("Foo<A>".hasGenericPlaceholderInBrackets(p: "A"))
        XCTAssertFalse("Foo<B>".hasGenericPlaceholderInBrackets(p: "A"))
        // A '(' before the generic clause disqualifies the match.
        XCTAssertFalse("foo(Foo<A>)".hasGenericPlaceholderInBrackets(p: "A"))
    }

    func testFixPrefixAndPostfixOperators() {
        XCTAssertEqual(
            "func -(x: Int) -> Int prefix".fixPrefixAndPostfixOperators(),
            "func -(x: Int) -> Int prefix")
        // Fixity marker sits right after `func opName` and before the parameter list.
        XCTAssertEqual(
            "func - prefix(x: Int) -> Int".fixPrefixAndPostfixOperators(),
            "prefix func -(x: Int) -> Int")
        XCTAssertEqual(
            "func ! postfix(x: Int) -> Bool".fixPrefixAndPostfixOperators(),
            "postfix func !(x: Int) -> Bool")
    }

    func testFixSubscriptGetSetInExtensions() {
        let extensionSource = "extension Foo {\n    subscript(i: Int) -> Int { get set }\n}"
        XCTAssertTrue(extensionSource.fixSubscriptGetSetInExtensions()
            .contains("{ get { fatalError() } set {} }"))

        // Protocol requirement syntax (`{ get set }`) must be left untouched.
        let protocolSource = "protocol Foo {\n    subscript(i: Int) -> Int { get set }\n}"
        XCTAssertTrue(protocolSource.fixSubscriptGetSetInExtensions()
            .contains("subscript(i: Int) -> Int { get set }"))
    }
}

final class ExtensionLabelTests: XCTestCase {
    func testParameterLabelStartingWithExtensionIsNotTheDemanglerMarker() {
        let s = "(extensionType: ExtensionType, factory: () -> AnyObject) -> ()"
        XCTAssertEqual(s.replaceExtensionParensWithAny(), s)
    }

    func testRealExtensionMarkersStillReplaced() {
        XCTAssertEqual("f(x: (extension in Foo))".replaceExtensionParensWithAny(), "f(x: Any)")
        XCTAssertEqual("(extension) y".replaceExtensionParensWithAny(), "Any y")
    }

    func testReplaceGenericPlaceholderPathsWithExtraAllowed() {
        let sig = "init(default: A.UnwrappedType?, val: A.ValueType)"
        XCTAssertEqual(
            sig.replaceGenericPlaceholderPathsWithAny(inScope: ["A"]),
            "init(default: Any?, val: Any)"
        )
        XCTAssertEqual(
            sig.replaceGenericPlaceholderPathsWithAny(inScope: ["A"], extraAllowed: ["UnwrappedType", "ValueType"]),
            "init(default: A.UnwrappedType?, val: A.ValueType)"
        )
    }

    func testReplaceGenericPlaceholderPathsWithAllowedByParam() {
        let sig = "decode<A, B>(_ t: A.Type, config: A.DecodingConfiguration, other: B.UnknownAssoc) where A: DecodableWithConfiguration"
        XCTAssertEqual(
            sig.replaceGenericPlaceholderPathsWithAny(
                inScope: ["A", "B"],
                allowedByParam: ["A": ["DecodingConfiguration"]]
            ),
            "decode<A, B>(_ t: A.Type, config: A.DecodingConfiguration, other: Any) where A: DecodableWithConfiguration"
        )
    }

    func testRemoveAnyConstraintsPreservesAnyPrefixedProtocols() {
        let decl = "public init<A1, B1>(_ k: KeyPath<A, B1>) where A1: Equatable, A1 == B1.Value, B1: AnyIntentValue, C: Any { fatalError() }"
        let cleaned = decl.removeAnyConstraintsFromWhereClause()
        XCTAssertTrue(cleaned.contains("B1: AnyIntentValue"), cleaned)
        XCTAssertTrue(cleaned.contains("A1 == B1.Value"), cleaned)
        XCTAssertFalse(cleaned.contains("C: Any"), cleaned)
    }
}
