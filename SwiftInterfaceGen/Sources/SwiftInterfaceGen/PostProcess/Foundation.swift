import Foundation

extension SwiftInterfaceGen {
    static func postProcessFoundation(_ code: String, parser: Parser) -> String {
        var c = code

        // 1. Foundation ObjC -> Swift renames (longest-first to avoid partial overlaps).
        let renames: [(String, String)] = [
            ("NSURLUbiquitousSharedItemPermissions", "URLUbiquitousSharedItemPermissions"),
            ("NSURLUbiquitousItemDownloadingStatus", "URLUbiquitousItemDownloadingStatus"),
            ("NSURLUbiquitousSharedItemRole", "URLUbiquitousSharedItemRole"),
            ("NSURLBookmarkResolutionOptions", "NSURL.BookmarkResolutionOptions"),
            ("NSURLRequestNetworkServiceType", "NSURLRequest.NetworkServiceType"),
            ("NSURLBookmarkCreationOptions", "NSURL.BookmarkCreationOptions"),
            ("NSDataBase64DecodingOptions", "NSData.Base64DecodingOptions"),
            ("NSDataBase64EncodingOptions", "NSData.Base64EncodingOptions"),
            ("NSInlinePresentationIntent", "InlinePresentationIntent"),
            ("NSLocaleLanguageDirection", "NSLocale.LanguageDirection"),
            ("NSURLRequestAttribution", "NSURLRequest.Attribution"),
            ("NSURLRequestCachePolicy", "NSURLRequest.CachePolicy"),
            ("NSBundleResourceRequest", "BundleResourceRequest"),
            ("NSStringCompareOptions", "NSString.CompareOptions"),
            ("NSSearchPathDomainMask", "FileManager.SearchPathDomainMask"),
            ("NSSearchPathDirectory", "FileManager.SearchPathDirectory"),
            ("NSURLFileProtectionType", "URLFileProtection"),
            ("NSURLFileResourceType", "URLFileResourceType"),
            ("NSNotificationCenter", "NotificationCenter"),
            ("NSPropertyListFormat", "PropertyListSerialization.PropertyListFormat"),
            ("NSHTTPCookieStorage", "HTTPCookieStorage"),
            ("NSDataWritingOptions", "NSData.WritingOptions"),
            ("NSDataSearchOptions", "NSData.SearchOptions"),
            ("NSTimeZoneNameStyle", "NSTimeZone.NameStyle"),
            ("NSOperationQueue", "OperationQueue"),
            ("NSURLResourceKey", "URLResourceKey"),
            ("NSCalculationError", "NSDecimalNumber.CalculationError"),
            ("NSDateFormatter", "DateFormatter"),
            ("NSRoundingMode", "NSDecimalNumber.RoundingMode"),
            ("NSProcessInfo", "ProcessInfo"),
            ("NSRunLoopMode", "RunLoop.Mode"),
            ("NSScanner", "Scanner"),
            ("NSTask", "Process"),
            ("NSPort", "Port"),
        ]
        for (old, new) in renames {
            c = c.replaceWord(old, with: new, allowPrecededByDot: false)
        }

        // 2. Strip inline `< where ...>` segments inside type paths (e.g.
        //    `FormatStyle< where Self == UnitInformationStorage>.ByteCount`).
        if let inlineWhereRegex = try? NSRegularExpression(
            pattern: "(?<=[A-Za-z0-9_])<\\s*where\\s+[^<>]+>(?=\\.)", options: []) {
            let range = NSRange(c.startIndex..<c.endIndex, in: c)
            c = inlineWhereRegex.stringByReplacingMatches(in: c, options: [], range: range, withTemplate: "")
        }

        // 3. Miscellaneous Foundation interface fixes.
        c = c.replacingOccurrences(of: "Range<Any>", with: "Range<Swift.Int>")
        c = c.replacingOccurrences(
            of: "public typealias CoreGraphics_CGFloat = CoreGraphics.CGFloat",
            with: "public typealias CoreGraphics_CGFloat = CGFloat")
        c = c.replacingOccurrences(of: ", XPC.XPCCodableObjectRepresentable", with: "")
        c = c.replacingOccurrences(of: "XPC.XPCCodableObjectRepresentable, ", with: "")
        c = c.replacingOccurrences(
            of: "public struct FloatingPointParseStrategy<A>: Codable, Hashable, Foundation.ParseStrategy {",
            with: "public struct FloatingPointParseStrategy<A: Foundation.FormatStyle>: Codable, Hashable, Foundation.ParseStrategy {")
        c = c.replacingOccurrences(
            of: "public struct IntegerParseStrategy<A>: Codable, Hashable, Foundation.ParseStrategy {",
            with: "public struct IntegerParseStrategy<A: Foundation.FormatStyle>: Codable, Hashable, Foundation.ParseStrategy {")
        c = c.replacingOccurrences(
            of: "public static var percent: Percent { get { fatalError() } }",
            with: "public static var percent: Decimal.FormatStyle.Percent { get { fatalError() } }")
        c = c.replacingOccurrences(
            of: "extension FormatStyle where Self: Dimension {",
            with: "extension FormatStyle {")
        if !c.contains("public static func decode(from decoder: Swift.Decoder) throws -> InlinePresentationIntent") {
            c = c.replacingOccurrences(
                of: "        public enum InlinePresentationIntentAttribute: AttributedStringKey, DecodableAttributedStringKey, EncodableAttributedStringKey, ObjectiveCConvertibleAttributedStringKey {",
                with: "        public enum InlinePresentationIntentAttribute: AttributedStringKey, DecodableAttributedStringKey, EncodableAttributedStringKey, ObjectiveCConvertibleAttributedStringKey {\n            public static func decode(from decoder: Swift.Decoder) throws -> InlinePresentationIntent { fatalError() }\n            public static func encode(_ value: InlinePresentationIntent, to encoder: Swift.Encoder) throws {}")
        }
        c = c.replacingOccurrences(
            of: "    public struct FormatStyle: Codable, Hashable, @unchecked Sendable {\n        public struct ByteCount {\n        }",
            with: """
                public struct FormatStyle: Codable, Hashable, @unchecked Sendable {
                    public struct ByteCount: Codable, Foundation.FormatStyle, Hashable, @unchecked Sendable {
                        public init(from decoder: any Swift.Decoder) throws { fatalError() }
                        public func encode(to encoder: Swift.Encoder) throws {}
                        public func hash(into hasher: inout Hasher) {}
                        public static func ==(_ lhs: ByteCount, _ rhs: ByteCount) -> Bool { fatalError() }
                        public func format(_ value: Measurement<A>) -> Swift.String { fatalError() }
                        public func locale(_ locale: Locale) -> Self { fatalError() }
                    }
            """)
        c = c.replacingOccurrences(
            of: "        public struct ByteCount {\n            public var allowedUnits: ByteCountFormatStyle.Units { get { fatalError() } set {} }\n            public var attributed: Measurement<UnitInformationStorage>.AttributedStyle.ByteCount { get { fatalError() } }",
            with: """
                    public struct ByteCount: Codable, Foundation.FormatStyle, Hashable, @unchecked Sendable {
                        public init(from decoder: any Swift.Decoder) throws { fatalError() }
                        public func encode(to encoder: Swift.Encoder) throws {}
                        public func hash(into hasher: inout Hasher) {}
                        public static func ==(_ lhs: ByteCount, _ rhs: ByteCount) -> Bool { fatalError() }
                        public func format(_ value: Measurement<A>) -> Swift.String { fatalError() }
                        public func locale(_ locale: Locale) -> Self { fatalError() }
                        public var allowedUnits: ByteCountFormatStyle.Units { get { fatalError() } set {} }
                        public var attributed: Measurement<UnitInformationStorage>.AttributedStyle.ByteCount { get { fatalError() } }
            """)
        if !c.contains("extension Measurement.FormatStyle: Foundation.FormatStyle") {
            c += "\nextension Measurement.FormatStyle: Foundation.FormatStyle where A: Dimension {}\n"
        }
        c = c.replacingOccurrences(
            of: "    public func `subscript`(dynamicMember: KeyPath<Measurement<A> GenericA { get { fatalError() } }\n",
            with: "")
        c = c.replacingOccurrences(
            of: "    public func `subscript`(dynamicMember: WritableKeyPath<Measurement<A> Measurement<A>.AttributedStyle { fatalError() }\n",
            with: "")
        c = c.replacingOccurrences(
            of: "public struct BaseMessageIdentifier<A>: Codable, Hashable, @unchecked Sendable {",
            with: "public struct BaseMessageIdentifier<A>: Codable, Hashable, NotificationCenter.MessageIdentifier, @unchecked Sendable {\n        public typealias MessageType = A")

        // 4. Guard Float80 conformance/members on non-x86_64 architectures.
        c = c.replacingOccurrences(
            of: "extension Swift.Float80: _FormatSpecifiable {\n    public var _arg: Swift.Float80 { get { fatalError() } }\n}",
            with: "#if arch(x86_64)\nextension Swift.Float80: _FormatSpecifiable {\n    public var _arg: Swift.Float80 { get { fatalError() } }\n}\n#endif")

        // 5. Default implementation for ContiguousBytes.withBytes so conformers like
        //    UnsafeRawBufferPointer and UnsafeMutableRawBufferPointer compile cleanly.
        let withBytesProto = "    func withBytes<GenericA, GenericB>(_ arg1: borrowing (RawSpan) throws (GenericB) -> GenericA) throws(GenericB) -> GenericA where GenericB: Error"
        if c.contains(withBytesProto) && !c.contains("extension ContiguousBytes {\n    public func withBytes") {
            c += "\nextension ContiguousBytes {\n    public func withBytes<GenericA, GenericB>(_ arg1: borrowing (RawSpan) throws (GenericB) -> GenericA) throws(GenericB) -> GenericA where GenericB: Error { fatalError() }\n}\n"
        }

        // 6. AttributedString.Runs.AttributesSlice1..5: constrain generic params to
        //    AttributedStringKey and align Iterator.next() return tuple with subscript.
        for n in 1...5 {
            let letters = ["A", "B", "C", "D", "E"].prefix(n)
            let rawParams = letters.joined(separator: ", ")
            let constrainedParams = letters.map { "\($0): AttributedStringKey" }.joined(separator: ", ")
            let anyTuple = (Array(repeating: "Any?", count: n) + ["Range<AttributedString.Index>"]).joined(separator: ", ")
            let valueTuple = (letters.map { "\($0).Value?" } + ["Range<AttributedString.Index>"]).joined(separator: ", ")
            c = c.replacingOccurrences(
                of: "public struct AttributesSlice\(n)<\(rawParams)>:",
                with: "public struct AttributesSlice\(n)<\(constrainedParams)>:")
            c = c.replacingOccurrences(
                of: "public func `subscript`(_ arg1: AttributedString.Index) -> (\(anyTuple)) { fatalError() }\n",
                with: "")
            c = c.replacingOccurrences(
                of: "public func next() -> (\(anyTuple))? { return nil }",
                with: "public func next() -> (\(valueTuple))? { return nil }")
        }

        // 7. Predicate / Expression parameter pack fixes.
        c = c.replacingOccurrences(
            of: "public init(_ arg1: (repeat PredicateExpressions.Variable<A>) -> any StandardPredicateExpression)",
            with: "public init(_ arg1: (repeat PredicateExpressions.Variable<each A>) -> any StandardPredicateExpression)")
        c = c.replacingOccurrences(
            of: "public init<each A>(_ arg1: repeat (PredicateExpressions.Variable<each A>, A))",
            with: "public init<each A>(_ arg1: repeat (PredicateExpressions.Variable<each A>, each A))")
        c = c.replacingOccurrences(
            of: "extension PredicateExpressions.ExpressionEvaluate where A: Decodable,  A: Encodable,  repeat each B: Decodable,  repeat each B: Encodable,  A.Output == Expression<Any, C> {",
            with: "extension PredicateExpressions.ExpressionEvaluate where A: PredicateExpression, A: Decodable, A: Encodable, repeat each B: Decodable, repeat each B: Encodable, A.Output == Expression<Any, C> {")
        c = c.replacingOccurrences(
            of: "extension PredicateExpressions.PredicateEvaluate where A: Decodable,  A: Encodable,  repeat each B: Decodable,  repeat each B: Encodable,  A.Output == Predicate<Any> {",
            with: "extension PredicateExpressions.PredicateEvaluate where A: PredicateExpression, A: Decodable, A: Encodable, repeat each B: Decodable, repeat each B: Encodable, A.Output == Predicate<Any> {")
        c = c.replacingOccurrences(
            of: "public static func build_evaluate<GenericA, GenericB>(_ arg1: GenericA, _ arg2: repeat GenericB) -> PredicateExpressions.PredicateEvaluate<GenericA, Any> where GenericA: PredicateExpression,  GenericB: PredicateExpression,  GenericA.Output == Predicate<Any> { fatalError() }",
            with: "public static func build_evaluate<GenericA, each GenericB>(_ arg1: GenericA, _ arg2: repeat each GenericB) -> PredicateExpressions.PredicateEvaluate<GenericA, repeat each GenericB> where GenericA: PredicateExpression,  repeat each GenericB: PredicateExpression,  GenericA.Output == Predicate<repeat (each GenericB).Output> { fatalError() }")
        c = c.replacingOccurrences(
            of: "public static func build_evaluate<GenericA, GenericB, GenericC>(_ arg1: GenericA, _ arg2: repeat GenericB) -> PredicateExpressions.ExpressionEvaluate<GenericA, Any, GenericC> where GenericA: PredicateExpression,  GenericB: PredicateExpression,  GenericA.Output == Expression<Any, GenericC> { fatalError() }",
            with: "public static func build_evaluate<GenericA, each GenericB, GenericC>(_ arg1: GenericA, _ arg2: repeat each GenericB) -> PredicateExpressions.ExpressionEvaluate<GenericA, repeat each GenericB, GenericC> where GenericA: PredicateExpression,  repeat each GenericB: PredicateExpression,  GenericA.Output == Expression<repeat (each GenericB).Output, GenericC> { fatalError() }")
        c = c.replacingOccurrences(
            of: "A.PredicateExpression.Output",
            with: "A.Output")

        // 8. Inside `enum PredicateExpressions { ... }`, qualify shadowed stdlib types
        //    (`Range`, `ClosedRange`, `KeyPath`) and add required Output bounds.
        if let predRange = findBraceBlock(in: c, headerPrefix: "public enum PredicateExpressions") {
            var block = String(c[predRange])
            block = block.replacingOccurrences(
                of: "public struct ClosedRange<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression {",
                with: "public struct ClosedRange<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression where A.Output: Comparable {")
            block = block.replacingOccurrences(
                of: "public struct Range<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression {",
                with: "public struct Range<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression where A.Output: Comparable {")
            block = block.replacingOccurrences(
                of: "public struct CollectionIndexSubscript<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression {",
                with: "public struct CollectionIndexSubscript<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression where A.Output: Collection {")
            block = block.replacingOccurrences(
                of: "public struct CollectionRangeSubscript<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression {",
                with: "public struct CollectionRangeSubscript<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression where A.Output: Collection {")
            block = block.replacingOccurrences(
                of: "public struct Filter<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression {",
                with: "public struct Filter<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression where A.Output: Swift.Sequence {")
            block = block.replacingOccurrences(
                of: "public struct SequenceMaximum<A: PredicateExpression>: CustomStringConvertible, PredicateExpression {",
                with: "public struct SequenceMaximum<A: PredicateExpression>: CustomStringConvertible, PredicateExpression where A.Output: Swift.Sequence {")
            block = block.replacingOccurrences(
                of: "public struct SequenceMinimum<A: PredicateExpression>: CustomStringConvertible, PredicateExpression {",
                with: "public struct SequenceMinimum<A: PredicateExpression>: CustomStringConvertible, PredicateExpression where A.Output: Swift.Sequence {")
            block = block.replacingOccurrences(
                of: "public struct SequenceAllSatisfy<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression {",
                with: "public struct SequenceAllSatisfy<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression where A.Output: Swift.Sequence {")
            block = block.replacingOccurrences(
                of: "public struct SequenceContainsWhere<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression {",
                with: "public struct SequenceContainsWhere<A: PredicateExpression, B>: CustomStringConvertible, PredicateExpression where A.Output: Swift.Sequence {")
            block = block.replacingOccurrences(
                of: "throws -> ClosedRange<A.Output>",
                with: "throws -> Swift.ClosedRange<A.Output>")
            block = block.replacingOccurrences(
                of: "throws -> Range<A.Output>",
                with: "throws -> Swift.Range<A.Output>")
            block = block.replacingOccurrences(
                of: "GenericB.Output == Range<GenericA.Output.Index>",
                with: "GenericB.Output == Swift.Range<GenericA.Output.Index>")
            block = block.replacingOccurrences(
                of: "KeyPath<A.Output, B> & Sendable",
                with: "Swift.KeyPath<A.Output, B> & Sendable")
            block = block.replacingOccurrences(
                of: "KeyPath<GenericA.Output, GenericB>",
                with: "Swift.KeyPath<GenericA.Output, GenericB>")
            block = block.replacingOccurrences(of: "Swift.Swift.", with: "Swift.")
            c.replaceSubrange(predRange, with: block)
        }

        // 9. Drop failable duplicate URL.init?(resolvingBookmarkData:...) when non-failable exists.
        if c.contains("public init(resolvingBookmarkData: __shared Data, options: NSURL.BookmarkResolutionOptions, relativeTo: __shared URL?, bookmarkDataIsStale: inout Swift.Bool) throws { fatalError() }") {
            c = c.replacingOccurrences(
                of: "    public init?(resolvingBookmarkData: __shared Data, options: NSURL.BookmarkResolutionOptions, relativeTo: __shared URL?, bookmarkDataIsStale: inout Swift.Bool) throws { fatalError() }\n",
                with: "")
        }

        // 10. Stub Objective-C classes from Foundation headers that are not exposed under
        //     these names in Swift's imported Foundation Clang module.
        let hiddenObjCClasses = [
            "NSAttributedStringMarkdownParsingOptions",
            "NSAttributedStringMarkdownSourcePosition",
            "NSLocalizedNumberFormatRule",
            "NSMorphologyCustomPronoun",
            "NSMorphologyPronoun",
            "NSPresentationIntent",
            "BundleResourceRequest",
            "NSInflectionRule",
            "NSTermOfAddress",
            "NSMorphology",
        ]
        for cls in hiddenObjCClasses where c.containsWord(cls) && c.range(of: "class \(cls)\\b", options: .regularExpression) == nil {
            c += "\nopen class \(cls): NSObject {}\n"
        }
        if c.containsWord("InlinePresentationIntent") && !c.contains("extension InlinePresentationIntent: Swift.Hashable") {
            c += "\nextension InlinePresentationIntent: Swift.Hashable {}\n"
        }

        return c
    }

    private static func findBraceBlock(in text: String, headerPrefix: String) -> Range<String.Index>? {
        guard let headerRange = text.range(of: headerPrefix),
              let openBrace = text.range(of: "{", range: headerRange.upperBound..<text.endIndex) else {
            return nil
        }
        var depth = 0
        var idx = openBrace.lowerBound
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "{" { depth += 1 }
            else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    return headerRange.lowerBound..<text.index(after: idx)
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }
}
