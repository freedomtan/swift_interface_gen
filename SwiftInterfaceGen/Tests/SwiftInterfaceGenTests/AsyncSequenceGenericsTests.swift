import XCTest
@testable import SwiftInterfaceGen

final class AsyncSequenceGenericsTests: XCTestCase {
    func testSimpleArgumentIsErased() {
        XCTAssertEqual(Parser.eraseAsyncSequenceGenerics("-> any Swift.AsyncSequence<Swift.Int>"), "-> any AsyncSequence")
    }

    func testNestedGenericArgumentIsErasedWhole() {
        XCTAssertEqual(
            Parser.eraseAsyncSequenceGenerics("any Swift.AsyncSequence<Self.Element == Foo.Ready<A.Bar>, Self.Failure == Foo.Err<Int>>"),
            "any AsyncSequence")
    }

    func testClosureArrowInsideArgumentDoesNotCloseEarly() {
        XCTAssertEqual(
            Parser.eraseAsyncSequenceGenerics("any AsyncSequence<(Int) -> Int>, tail"),
            "any AsyncSequence, tail")
    }

    func testMultipleOccurrencesAndSurroundingTextKept() {
        XCTAssertEqual(
            Parser.eraseAsyncSequenceGenerics("(a: any AsyncSequence<Foo<Int>>, b: any Swift.AsyncSequence<Int>) -> ()"),
            "(a: any AsyncSequence, b: any AsyncSequence) -> ()")
    }

    func testUnrelatedTypesAndIdentifiersAreUntouched() {
        XCTAssertEqual(Parser.eraseAsyncSequenceGenerics("any Sequence<Foo<Int>>"), "any Sequence<Foo<Int>>")
        XCTAssertEqual(Parser.eraseAsyncSequenceGenerics("many AsyncSequence<Int>"), "many AsyncSequence<Int>")
    }
}
