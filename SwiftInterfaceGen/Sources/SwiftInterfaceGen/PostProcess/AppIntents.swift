import Foundation

extension SwiftInterfaceGen {
    static func postProcessAppIntents(_ code: String, parser: Parser) -> String {
        var c = code

        // 1. Constrain EntityProperty<A>, IntentParameter<A>, IntentParameterContext<A>,
        //    _IntentUpdatableEntityProperty<A, B, C>, _UpdatableEntityProperty<A, B>, etc.
        c = c.replacingOccurrences(
            of: "@_fixed_layout public class EntityProperty<A>: AnyIntentValue, CustomStringConvertible {",
            with: "@_fixed_layout public class EntityProperty<A: _IntentValue>: AnyIntentValue, CustomStringConvertible {")
        c = c.replacingOccurrences(
            of: "@_fixed_layout public class IntentParameter<A>: AnyIntentValue {",
            with: "@_fixed_layout public class IntentParameter<A: _IntentValue>: AnyIntentValue {")
        c = c.replacingOccurrences(
            of: "public struct IntentParameterContext<A>: AnyIntentValue {",
            with: "public struct IntentParameterContext<A: _IntentValue>: AnyIntentValue {")
        c = c.replacingOccurrences(
            of: "@_fixed_layout final public class _IntentUpdatableEntityProperty<A, B, C>: AnyIntentValue, _IntentUpdatableEntityPropertyRepresentable {",
            with: "@_fixed_layout final public class _IntentUpdatableEntityProperty<A, B: _IntentValue, C>: AnyIntentValue, _IntentUpdatableEntityPropertyRepresentable {")
        c = c.replacingOccurrences(
            of: "@_fixed_layout final public class _UpdatableEntityProperty<A, B>: AnyIntentValue {",
            with: "@_fixed_layout final public class _UpdatableEntityProperty<A, B: _IntentValue>: AnyIntentValue {")
        c = c.replacingOccurrences(
            of: "public struct AppIntentConstraintBuilder<A>:",
            with: "public struct AppIntentConstraintBuilder<A: AppIntent>:")
        c = c.replacingOccurrences(
            of: "public enum AppIntentConstraintBuilder<A>:",
            with: "public enum AppIntentConstraintBuilder<A: AppIntent>:")
        c = c.replacingOccurrences(
            of: "public struct _AppIntentConstraint<A>:",
            with: "public struct _AppIntentConstraint<A: AppIntent>:")
        c = c.replacingOccurrences(
            of: "public struct ParameterSummarySwitchCondition<A, B, C>:",
            with: "public struct ParameterSummarySwitchCondition<A, B: _IntentValue, C>:")
        c = c.replacingOccurrences(
            of: "public struct StringFromIntResolver<A, B>: Hashable, Resolver {",
            with: "public struct StringFromIntResolver<A: _IntentValue, B: _IntentValue>: Hashable, Resolver {")
        c = c.replacingOccurrences(
            of: "public struct EntityPropertyKey_V1<A, B>: Codable, Hashable, @unchecked Sendable {",
            with: "public struct EntityPropertyKey_V1<A, B: _IntentValue>: Codable, Hashable, @unchecked Sendable {")
        c = c.replacingOccurrences(
            of: "@_fixed_layout public class _EntityDeferredPropertyValue<A, B>: _DeferredIntentValue, _IntentValue {",
            with: "@_fixed_layout final public class _EntityDeferredPropertyValue<A: AppEntity, B: _IntentValue>: _DeferredIntentValue, _IntentValue {")
        c = c.replacingOccurrences(
            of: "public struct SystemEntityQuery<A>: DynamicOptionsProvider, EntityQuery,",
            with: "public struct SystemEntityQuery<A: AppEntity>: DynamicOptionsProvider, EntityQuery,")
        c = c.replacingOccurrences(
            of: "public struct UniqueAppEntityProvider<A>: DynamicOptionsProvider, EntityQuery,",
            with: "public struct UniqueAppEntityProvider<A: AppEntity>: DynamicOptionsProvider, EntityQuery,")
        c = c.replacingOccurrences(
            of: "public struct _TransientAppEntityQuery<A>: DynamicOptionsProvider, EntityQuery,",
            with: "public struct _TransientAppEntityQuery<A: AppEntity>: DynamicOptionsProvider, EntityQuery,")
        c = c.replacingOccurrences(
            of: "public struct _UniqueEntityProvider<A>: DynamicOptionsProvider, EntityQuery,",
            with: "public struct _UniqueEntityProvider<A: AppEntity>: DynamicOptionsProvider, EntityQuery,")
        c = c.replacingOccurrences(
            of: "public struct _RawRepresentableStringQuery<A>: DynamicOptionsProvider, EntityQuery,",
            with: "public struct _RawRepresentableStringQuery<A: RawRepresentable & AppEntity>: DynamicOptionsProvider, EntityQuery,")
        c = c.replacingOccurrences(
            of: "associatedtype Mailbox: Mailbox",
            with: "associatedtype Mailbox")
        c = c.replacingOccurrences(
            of: "[Any : EntityPropertyValues_V1<Self.Entity>]",
            with: "[AnyHashable : EntityPropertyValues_V1<Self.Entity>]")
        c = c.replacingOccurrences(
            of: ".Specification<A, Any>",
            with: ".Specification<A>")
        c = c.replacingOccurrences(
            of: "extension IntentParameter where A.ValueType == Duration {",
            with: "extension IntentParameter where A.ValueType == Swift.Duration {")
        c = c.replacingOccurrences(
            of: "DefaultValue.ValueType == Duration",
            with: "DefaultValue.ValueType == Swift.Duration")
        c = c.replacingOccurrences(
            of: "Self.Target._IntentValue.ValueType",
            with: "Self.Target.ValueType")
        c = c.replacingOccurrences(
            of: "public static func buildBlock(_ arg1: StaticMigrationMapping_v1<A, B>...) -> [PartialKeyPath<B> & Sendable : MigrationValue_v1<A>] { return [:] }",
            with: "public static func buildBlock<A, B>(_ arg1: StaticMigrationMapping_v1<A, B>...) -> [PartialKeyPath<B> & Sendable : MigrationValue_v1<A>] { return [:] }")
        c = c.replacingOccurrences(
            of: "public static func buildExpression(_ arg1: StaticMigrationMapping_v1<A, B>) -> StaticMigrationMapping_v1<A, B> { fatalError() }",
            with: "public static func buildExpression<A, B>(_ arg1: StaticMigrationMapping_v1<A, B>) -> StaticMigrationMapping_v1<A, B> { fatalError() }")
        c = c.replacingOccurrences(
            of: "public static func buildExpression(_ arg1: EntityQueryPropertyDeclaration<A, B>) -> EntityQueryPropertyDeclaration<A, B> { fatalError() }",
            with: "public static func buildExpression<A, B>(_ arg1: EntityQueryPropertyDeclaration<A, B>) -> EntityQueryPropertyDeclaration<A, B> { fatalError() }")
        c = c.replacingOccurrences(
            of: "public static func buildBlock(_ arg1: EntityQuerySortableByProperty<A>...) -> [EntityQuerySortableByProperty<A>] { return [] }",
            with: "public static func buildBlock<A>(_ arg1: EntityQuerySortableByProperty<A>...) -> [EntityQuerySortableByProperty<A>] { return [] }")
        c = c.replacingOccurrences(
            of: "public static func buildBlock(_ arg1: [_AssistantIntent.Phrase<A>]...) -> [_AssistantIntent.Phrase<A>] { return [] }",
            with: "public static func buildBlock<A>(_ arg1: [_AssistantIntent.Phrase<A>]...) -> [_AssistantIntent.Phrase<A>] { return [] }")
        c = c.replacingOccurrences(
            of: "public static func buildBlock() -> [_AssistantUniqueEntityExample.Phrase<A>] { return [] }",
            with: "public static func buildBlock<A>() -> [_AssistantUniqueEntityExample.Phrase<A>] { return [] }")
        c = c.replacingOccurrences(
            of: "public static func buildExpression(_ arg1: _FormattedValueEntity<A>) -> _NLGRepresentationEntity<A> where A: AppEntity { fatalError() }",
            with: "public static func buildExpression<A>(_ arg1: _FormattedValueEntity<A>) -> _NLGRepresentationEntity<A> where A: AppEntity { fatalError() }")
        c = c.replacingOccurrences(
            of: "public init<A1>(_ arg1: repeat KeyPath<A, EntityProperty<A1>>, isUnlabeled: Swift.Bool, block: ((repeat A1) -> Swift.String)?) where A1: _IntentValue",
            with: "public init<each A1>(_ arg1: repeat KeyPath<A, EntityProperty<each A1>>, isUnlabeled: Swift.Bool, block: ((repeat each A1) -> Swift.String)?) where repeat each A1: _IntentValue")
        c = c.replacingOccurrences(
            of: "public func reduceParameters<A1, B1>(into: A1, including: repeat KeyPath<Self, IntentParameter<B1>>, reducer: (inout A1, Swift.String, Swift.String) -> ()) -> A1",
            with: "public func reduceParameters<A1, each B1>(into: A1, including: repeat KeyPath<Self, IntentParameter<each B1>>, reducer: (inout A1, Swift.String, Swift.String) -> ()) -> A1")
        c = c.replacingOccurrences(
            of: "public func targetContentIdentifier<A1>(including: repeat KeyPath<Self, IntentParameter<A1>>) -> Swift.String where A1: _IntentValue,  A1: Sendable",
            with: "public func targetContentIdentifier<each A1>(including: repeat KeyPath<Self, IntentParameter<each A1>>) -> Swift.String where repeat each A1: _IntentValue, repeat each A1: Sendable")
        c = c.replacingOccurrences(
            of: "extension AppEntityQueryReferenceV1 where A.DefaultQuery: EntityPropertyQuery {",
            with: "extension AppEntityQueryReferenceV1 where A: AppEntity, A.DefaultQuery: EntityPropertyQuery {")
        c = c.replacingOccurrences(
            of: "public func requestConfirmation<A1>(conditions: ConfirmationConditions, actionName: ConfirmationActionName, dialog: IntentDialog?, showDialogAsPrompt: Swift.Bool, snippetIntent: A1?) async throws -> () where A1: SnippetIntent,  A1.PerformResult: ReturnsValue",
            with: "public func requestConfirmation<A1>(conditions: ConfirmationConditions, actionName: ConfirmationActionName, dialog: IntentDialog?, showDialogAsPrompt: Swift.Bool, snippetIntent: A1?) async throws -> () where A1: SnippetIntent,  A1.PerformResult: IntentResult")

        // 1b. Generic ResolverSpecification stub + _IntentValue conformances for Foundation/CoreLocation types.
        if !c.contains("public struct _DefaultResolverSpecification<Output: _IntentValue>") {
            c += """

            public struct _DefaultResolverSpecification<Output: _IntentValue>: ResolverSpecification {
                public func makeIterator() -> IndexingIterator<[Swift.Int]> { fatalError() }
            }
            extension _IntentValue {
                public static var defaultResolverSpecification: _DefaultResolverSpecification<Self> { fatalError() }
            }
            extension Measurement: _IntentValue {
                public typealias ValueType = Self
                public typealias UnwrappedType = Self
                public typealias Specification = _DefaultResolverSpecification<Self>
            }
            extension DateInterval: _IntentValue {
                public typealias ValueType = Self
                public typealias UnwrappedType = Self
                public typealias Specification = _DefaultResolverSpecification<Self>
            }
            extension CLPlacemark: _IntentValue {
                public typealias ValueType = CLPlacemark
                public typealias UnwrappedType = CLPlacemark
                public typealias Specification = _DefaultResolverSpecification<CLPlacemark>
                public static var defaultResolverSpecification: _DefaultResolverSpecification<CLPlacemark> { fatalError() }
            }
            extension DateComponents: _IntentValue {
                public typealias ValueType = DateComponents
                public typealias UnwrappedType = DateComponents
                public typealias Specification = _DefaultResolverSpecification<DateComponents>
                public static var defaultResolverSpecification: _DefaultResolverSpecification<DateComponents> { fatalError() }
            }
            extension CVReadOnlyPixelBuffer: _IntentValue {
                public typealias ValueType = CVReadOnlyPixelBuffer
                public typealias UnwrappedType = CVReadOnlyPixelBuffer
                public typealias Specification = _DefaultResolverSpecification<CVReadOnlyPixelBuffer>
                public static var defaultResolverSpecification: _DefaultResolverSpecification<CVReadOnlyPixelBuffer> { fatalError() }
            }
            extension Calendar.RecurrenceRule: _IntentValue {
                public typealias ValueType = Calendar.RecurrenceRule
                public typealias UnwrappedType = Calendar.RecurrenceRule
                public typealias Specification = _DefaultResolverSpecification<Calendar.RecurrenceRule>
                public static var defaultResolverSpecification: _DefaultResolverSpecification<Calendar.RecurrenceRule> { fatalError() }
            }
            extension NSNull: _IntentValue {
                public typealias ValueType = NSNull
                public typealias UnwrappedType = NSNull
                public typealias Specification = _DefaultResolverSpecification<NSNull>
                public static var defaultResolverSpecification: _DefaultResolverSpecification<NSNull> { fatalError() }
            }
            extension Date: _IntentValue {
                public typealias ValueType = Self
                public typealias UnwrappedType = Self
                public typealias Specification = _DefaultResolverSpecification<Self>
            }
            extension URL: _IntentValue {
                public typealias ValueType = Self
                public typealias UnwrappedType = Self
                public typealias Specification = _DefaultResolverSpecification<Self>
            }
            extension AttributedString: _IntentValue {
                public typealias ValueType = Self
                public typealias UnwrappedType = Self
                public typealias Specification = _DefaultResolverSpecification<Self>
            }
            extension ChangeOperation {
                public typealias Specification = _DefaultResolverSpecification<Self>
            }
            extension FavoriteOperation {
                public typealias Specification = _DefaultResolverSpecification<Self>
            }
            extension IntentMessageAttribute {
                public typealias Specification = _DefaultResolverSpecification<Self>
            }
            extension Never {
                public typealias Dialog = Never
                public typealias Snippet = Never
                public func perform() async throws -> Never { fatalError() }
            }
            public struct _StubParameterSummary: ParameterSummary {
                public typealias Intent = EmptySnippetIntent
            }
            public struct _StubEntityPropertyUpdatingIntent: _EntityPropertyUpdatingIntent {
                public typealias PerformResult = Never
                public typealias SummaryContent = _StubParameterSummary
                public typealias PropertyReference = _IntentUpdatableEntityProperty<IntentMessagePrototype, ChangeOperation, Never>
                public init() { fatalError() }
                public static var title: LocalizedStringResource { fatalError() }
                public static var persistentIdentifier: Swift.String { fatalError() }
                public static var parameterSummary: _StubParameterSummary { fatalError() }
                public func perform() async throws -> Never { fatalError() }
                public static var binding: KeyPath<Any, PropertyReference> { fatalError() }
                public var entity: Any { get { fatalError() } set {} }
                public var property: Any { get { fatalError() } set {} }
            }
            """
        }

        // Remove covariant `Self` from non-final ObjC _IntentValue conformances by replacing defaultResolverSpecification
        // inside `extension _IntentValue`.
        c = c.replacingOccurrences(
            of: "extension _IntentValue {\n    public static var defaultResolverSpecification: _DefaultResolverSpecification<Self> { fatalError() }\n}",
            with: "extension _IntentValue {\n    public static var defaultResolverSpecification: _DefaultResolverSpecification<Self.ValueType> { fatalError() }\n}")
        c = c.replacingOccurrences(
            of: "extension Array: _IntentValue where Element: _IntentValue {",
            with: "extension Array: _IntentValue where Element: _IntentValue {\n    public typealias ValueType = Self\n    public typealias UnwrappedType = Self\n    public typealias Specification = _DefaultResolverSpecification<Self>")
        c = c.replacingOccurrences(
            of: "extension Optional: _IntentValue where Wrapped: _IntentValue {",
            with: "extension Optional: _IntentValue where Wrapped: _IntentValue {\n    public typealias ValueType = Self\n    public typealias UnwrappedType = Self\n    public typealias Specification = _DefaultResolverSpecification<Self>")
        c = c.replacingOccurrences(
            of: "extension Set: _IntentValue where Element: _IntentValue {",
            with: "extension Set: _IntentValue where Element: _IntentValue {\n    public typealias ValueType = Self\n    public typealias UnwrappedType = Self\n    public typealias Specification = _DefaultResolverSpecification<Self>")
        // Ensure idempotency for Array/Optional/Set insertions.
        c = c.replacingOccurrences(
            of: "    public typealias ValueType = Self\n    public typealias UnwrappedType = Self\n    public typealias Specification = _DefaultResolverSpecification<Self>\n    public typealias ValueType = Self\n    public typealias UnwrappedType = Self\n    public typealias Specification = _DefaultResolverSpecification<Self>",
            with: "    public typealias ValueType = Self\n    public typealias UnwrappedType = Self\n    public typealias Specification = _DefaultResolverSpecification<Self>")

        // Add PerformResult = Never + perform() on AppIntent conformers missing them.
        let performResultTypes = [
            "EmptySnippetIntent",
            "OpenURLIntent", "PlayVideoIntentPrototype", "RunSystemShortcutIntent",
            "SendMailIntentPrototype", "SendMessageIntentPrototype",
            "SetMailMessageIsReadIntentPrototype", "ShowInAppStringSearchResultsIntentPrototype",
            "ShowStringSearchResultsInAppIntentPrototype", "_CopyIntent", "_CutIntent",
            "_ExitMarkupIntent", "_OpenURLIntent", "_PasteIntent",
            "_SynthesizedCopyIntent", "_SynthesizedEnterMarkupIntent",
            "_SynthesizedPreviewIntent", "_UndoIntent",
        ]
        for t in performResultTypes {
            if let r = c.range(of: "public struct \(t)(?:<[^>]+>)?:[^\n]*AppIntent[^\n]*\\{", options: .regularExpression) {
                let matched = String(c[r])
                let after = c[r.upperBound...]
                let bodyEnd = after.range(of: "\n}")?.lowerBound ?? after.endIndex
                let body = after[..<bodyEnd]
                var insert = ""
                if !body.contains("typealias PerformResult") {
                    insert += "\n    public typealias PerformResult = Never"
                }
                if !body.contains("typealias SummaryContent") {
                    insert += "\n    public typealias SummaryContent = _StubParameterSummary"
                }
                if !body.contains("func perform() async throws -> Never") {
                    insert += "\n    public func perform() async throws -> Never { fatalError() }"
                }
                if !body.contains("var parameterSummary:") {
                    insert += "\n    public static var parameterSummary: _StubParameterSummary { fatalError() }"
                }
                if !insert.isEmpty {
                    c.replaceSubrange(r, with: matched + insert)
                }
            }
        }
        // Replace `parameterSummary: Any` / `some Sendable` on AppIntent conformers using `_StubParameterSummary`
        c = c.replacingOccurrences(
            of: "    public static var parameterSummary: Any { get { fatalError() } }",
            with: "    public static var parameterSummary: _StubParameterSummary { fatalError() }")
        c = c.replacingOccurrences(
            of: "    public static var parameterSummary: some Sendable { get { fatalError() } }",
            with: "    public static var parameterSummary: _StubParameterSummary { fatalError() }")
        // Fix StringSearchCriteria.SearchScopes
        c = c.replacingOccurrences(
            of: "    public typealias SearchScopes = Any",
            with: "    public typealias SearchScopes = [StringSearchScope]")
        // Final-pass targeted singletons in AppIntents.
        c = c.replacingOccurrences(
            of: "    public static var defaultResolverSpecification: _DefaultResolverSpecification<Self> { fatalError() }\n",
            with: "    public static var defaultResolverSpecification: _DefaultResolverSpecification<Self.ValueType> { fatalError() }\n")
        c = c.replacingOccurrences(
            of: "    public static var defaultResolverSpecification: EmptyResolverSpecification<Self> { get { fatalError() } }",
            with: "    public static var defaultResolverSpecification: EmptyResolverSpecification<ChangeOperation> { get { fatalError() } }")
        c = c.replacingOccurrences(
            of: "    public static func buildBlock() -> [_AssistantIntent.Phrase<A>] { return [] }",
            with: "    public static func buildBlock<A>() -> [_AssistantIntent.Phrase<A>] { return [] }")
        c = c.replacingOccurrences(
            of: "    public static func buildExpression(_ arg1: _AssistantIntent.Phrase<A>) -> [_AssistantIntent.Phrase<A>] { return [] }",
            with: "    public static func buildExpression<A>(_ arg1: _AssistantIntent.Phrase<A>) -> [_AssistantIntent.Phrase<A>] { return [] }")
        c = c.replacingOccurrences(
            of: "    public static func buildBlock(_ arg1: _AssistantIntent.Phrase<A>...) -> [_AssistantIntent.Phrase<A>] { return [] }",
            with: "    public static func buildBlock<A>(_ arg1: _AssistantIntent.Phrase<A>...) -> [_AssistantIntent.Phrase<A>] { return [] }")
        c = c.replacingOccurrences(
            of: "    public static func buildBlock(_ arg1: [_AssistantUniqueEntityExample.Phrase<A>]...) -> [_AssistantUniqueEntityExample.Phrase<A>] { return [] }",
            with: "    public static func buildBlock<A>(_ arg1: [_AssistantUniqueEntityExample.Phrase<A>]...) -> [_AssistantUniqueEntityExample.Phrase<A>] { return [] }")
        c = c.replacingOccurrences(
            of: "    public static func buildBlock(_ arg1: _AssistantUniqueEntityExample.Phrase<A>...) -> [_AssistantUniqueEntityExample.Phrase<A>] { return [] }",
            with: "    public static func buildBlock<A>(_ arg1: _AssistantUniqueEntityExample.Phrase<A>...) -> [_AssistantUniqueEntityExample.Phrase<A>] { return [] }")
        c = c.replacingOccurrences(
            of: "    public static func buildExpression(_ arg1: _AssistantUniqueEntityExample.Phrase<A>) -> [_AssistantUniqueEntityExample.Phrase<A>] { return [] }",
            with: "    public static func buildExpression<A>(_ arg1: _AssistantUniqueEntityExample.Phrase<A>) -> [_AssistantUniqueEntityExample.Phrase<A>] { return [] }")
        c = c.replacingOccurrences(
            of: "    public static func buildExpression(_ arg1: _FormattedValueIntent<A>) -> _NLGRepresentationIntent<A> where A: AppIntent { fatalError() }",
            with: "    public static func buildExpression<A>(_ arg1: _FormattedValueIntent<A>) -> _NLGRepresentationIntent<A> where A: AppIntent { fatalError() }")
        c = c.replacingOccurrences(
            of: "    public static func buildExpression(_ arg1: _FormattedValueIntent<A>) -> _NLGRepresentationIntent<A> { fatalError() }",
            with: "    public static func buildExpression<A>(_ arg1: _FormattedValueIntent<A>) -> _NLGRepresentationIntent<A> { fatalError() }")
        c = c.replacingOccurrences(
            of: "    public static func buildExpression(_ arg1: EntityQuerySortableByProperty<A>) -> EntityQuerySortableByProperty<A> { fatalError() }",
            with: "    public static func buildExpression<A>(_ arg1: EntityQuerySortableByProperty<A>) -> EntityQuerySortableByProperty<A> { fatalError() }")
        c = c.replacingOccurrences(
            of: "    public subscript<GenericA>(arg1: GenericA.Type) -> GenericA.Value? where GenericA: IntentContextStorageKey { get { return nil } }\n",
            with: "")
        c = c.replacingOccurrences(
            of: "    public subscript(_ arg1: Swift.Int) -> A.ID { get { fatalError() } }",
            with: "    public subscript(_ arg1: Swift.Int) -> Any { get { fatalError() } }")
        c = c.replacingOccurrences(
            of: "    public static func buildPartialBlock<GenericA, GenericB>(accumulated: ResolverSpecificationBuilder<A>.Specification<A>, next: GenericB)",
            with: "    public static func buildPartialBlock<GenericB>(accumulated: ResolverSpecificationBuilder<A>.Specification<A>, next: GenericB)")
        c = c.replacingOccurrences(
            of: "where GenericA: Resolver,  GenericB: Resolver { fatalError() }",
            with: "where GenericB: Resolver { fatalError() }")
        c = c.replacingOccurrences(
            of: "extension _EntityQueryRunner where A: EnumerableEntityQuery {\n    public func allEntities() async throws -> A.Result { fatalError() }",
            with: "extension _EntityQueryRunner where A: EnumerableEntityQuery {\n    public func allEntities() async throws -> IntentItemCollection<A.Entity> { fatalError() }")
        c = c.replacingOccurrences(
            of: "public struct _EntityQueryRunner<A>: Codable, Hashable, @unchecked Sendable {",
            with: "public struct _EntityQueryRunner<A: EntityQuery>: Codable, Hashable, @unchecked Sendable {")
        c = c.replacingOccurrences(
            of: "    public func results() async throws -> A.Result { fatalError() }",
            with: "    public func results() async throws -> IntentItemCollection<A> { fatalError() }")
        c = c.replacingOccurrences(
            of: "    public func suggestedEntities() async throws -> A.Result { fatalError() }",
            with: "    public func suggestedEntities() async throws -> IntentItemCollection<A> { fatalError() }")
        c = c.replacingOccurrences(
            of: "    public func allEntities() async throws -> A.Result { fatalError() }",
            with: "    public func allEntities() async throws -> IntentItemCollection<A> { fatalError() }")
        c = c.replacingOccurrences(
            of: "    public func requestConfirmation<A1>(conditions: ConfirmationConditions, actionName: ConfirmationActionName, dialog: IntentDialog?, showDialogAsPrompt: Swift.Bool, snippetIntent: A1?) async throws -> () where A1: SnippetIntent,  A1.PerformResult: IntentResult",
            with: "    public func requestConfirmation<A1>(conditions: ConfirmationConditions, actionName: ConfirmationActionName, dialog: IntentDialog?, showDialogAsPrompt: Swift.Bool, snippetIntent: A1?) async throws -> () where A1: SnippetIntent")
        c = c.replacingOccurrences(
            of: "-> A1.PerformResult.IntentResult.Value where A1: SnippetIntent,  A1.PerformResult: ReturnsValue",
            with: "-> Never where A1: SnippetIntent,  A1.PerformResult: ReturnsValue")
        c = c.replacingOccurrences(
            of: "public init<A1>(_ arg1: repeat KeyPath<A, EntityProperty<A1>>, as:",
            with: "public init<each A1>(_ arg1: repeat KeyPath<A, EntityProperty<each A1>>, as:")
        c = c.replacingOccurrences(
            of: "block: ((repeat A1) -> Swift.String)?) where A1: _IntentValue",
            with: "block: ((repeat each A1) -> Swift.String)?) where repeat each A1: _IntentValue")
        c = c.replacingOccurrences(
            of: "where repeat each A1: _IntentValue,  A1: Sendable",
            with: "where repeat each A1: _IntentValue, repeat each A1: Sendable")
        c = c.replacingOccurrences(
            of: "where B1: _IntentValue,  B1: Sendable { fatalError() }",
            with: "where repeat each B1: _IntentValue, repeat each B1: Sendable { fatalError() }")
        c = c.replacingOccurrences(
            of: "IntentParameter<Any>",
            with: "IntentParameter<ChangeOperation>")
        c = c.replacingOccurrences(
            of: "    static var searchScopes: Any { get }",
            with: "    static var searchScopes: Self.Criteria.SearchScopes { get }")
        // Replace `defaultResolverSpecification` return type on non-generic _EntityQueryRunner methods
        c = c.replacingOccurrences(
            of: "    public func results() async throws -> IntentItemCollection<A> { fatalError() }\n    public func defaultResult() async -> Any? { return nil }\n    public func suggestedEntities() async throws -> IntentItemCollection<A> { fatalError() }",
            with: "    public func results() async throws -> IntentItemCollection<A.Entity> { fatalError() }\n    public func defaultResult() async -> Any? { return nil }\n    public func suggestedEntities() async throws -> IntentItemCollection<A.Entity> { fatalError() }")
        // FavoriteOperation & IntentMessageAttribute ValueType/UnwrappedType
        for e in ["FavoriteOperation", "IntentMessageAttribute"] {
            if let r = c.range(of: "public enum \(e):[^\n]*\\{[\\s\\S]*?public typealias UnwrappedType = ChangeOperation", options: .regularExpression) {
                let fixed = c[r]
                    .replacingOccurrences(of: "public typealias ValueType = ChangeOperation", with: "public typealias ValueType = Self")
                    .replacingOccurrences(of: "public typealias UnwrappedType = ChangeOperation", with: "public typealias UnwrappedType = Self")
                c.replaceSubrange(r, with: fixed)
            }
        }
        // _EntityDeferredPropertyValue: provide explicit Entity/ValueType/defaultResolverSpecification
        if let r = c.range(of: "@_fixed_layout final public class _EntityDeferredPropertyValue<A: AppEntity, B: _IntentValue>: _DeferredIntentValue, _IntentValue {", options: .literal) {
            let tail = c[r.upperBound...].prefix(600)
            if !tail.contains("typealias Entity =") {
                c.replaceSubrange(r, with: "@_fixed_layout final public class _EntityDeferredPropertyValue<A: AppEntity, B: _IntentValue>: _DeferredIntentValue, _IntentValue {\n    public typealias Entity = A\n    public typealias Value = B")
            }
        }
        c = c.replacingOccurrences(
            of: "    public static var defaultResolverSpecification: _DefaultResolverSpecification<Self.ValueType> { fatalError() }\n    public struct __deallocating_deinit:",
            with: "    public static var defaultResolverSpecification: _DefaultResolverSpecification<ChangeOperation> { fatalError() }\n    public struct __deallocating_deinit:")
        // ParameterSummary*CaseCondition: missing Summary witness
        for t in ["ParameterSummaryCaseCondition", "ParameterSummaryDefaultCaseCondition", "ParameterSummaryTupleCaseCondition"] {
            if let r = c.range(of: "public struct \(t)<A, B, C>: _ParameterSummarySwitchCase {", options: .literal) {
                let tail = c[r.upperBound...].prefix(200)
                if !tail.contains("typealias Summary =") {
                    c.replaceSubrange(r, with: "public struct \(t)<A, B, C>: _ParameterSummarySwitchCase {\n    public typealias Summary = _StubParameterSummary")
                }
            }
        }
        // _IntentUpdatableEntityProperty: missing Intent witness
        if let r = c.range(of: "@_fixed_layout final public class _IntentUpdatableEntityProperty<A, B: _IntentValue, C>: AnyIntentValue, _IntentUpdatableEntityPropertyRepresentable {", options: .literal) {
            let tail = c[r.upperBound...].prefix(200)
            if !tail.contains("typealias Intent =") {
                c.replaceSubrange(r, with: "@_fixed_layout final public class _IntentUpdatableEntityProperty<A, B: _IntentValue, C>: AnyIntentValue, _IntentUpdatableEntityPropertyRepresentable {\n    public typealias Intent = _StubEntityPropertyUpdatingIntent")
            }
        }
        // _ModelDelegationConfiguration.Configuration: AppUnionValue witness
        if let r = c.range(of: "public enum Configuration: AppUnionValue, TypeDisplayRepresentable, _IntentValue, _IntentValueRepresentable {", options: .literal) {
            let tail = c[r.upperBound...].prefix(400)
            if !tail.contains("typealias Cases =") {
                c.replaceSubrange(r, with: "public enum Configuration: AppUnionValue, TypeDisplayRepresentable, _IntentValue, _IntentValueRepresentable {\n        public typealias Cases = ConfigurationCases")
            }
        }
        c = c.replacingOccurrences(
            of: "        public static var caseDisplayRepresentations: [AnyHashable : DisplayRepresentation] { get { return [:] } }\n        public static var defaultResolverSpecification: EmptyResolverSpecification<ChangeOperation> { get { fatalError() } }\n        public static var typeDisplayRepresentation: TypeDisplayRepresentation { get { fatalError() } }\n        public enum ConfigurationCases:",
            with: "        public static var caseDisplayRepresentations: [ConfigurationCases : DisplayRepresentation] { get { return [:] } }\n        public static var defaultResolverSpecification: EmptyResolverSpecification<ChangeOperation> { get { fatalError() } }\n        public static var typeDisplayRepresentation: TypeDisplayRepresentation { get { fatalError() } }\n        public enum ConfigurationCases:")
        // _OpenURLIntent: missing NeverResult witness
        if let r = c.range(of: "public struct _OpenURLIntent: AppIntent, PersistentlyIdentifiable, SystemIntent, _SupportsAppDependencies, _URLRepresentableIntent {", options: .literal) {
            let tail = c[r.upperBound...].prefix(250)
            if !tail.contains("typealias NeverResult =") {
                c.replaceSubrange(r, with: "public struct _OpenURLIntent: AppIntent, PersistentlyIdentifiable, SystemIntent, _SupportsAppDependencies, _URLRepresentableIntent {\n    public typealias NeverResult = Never")
            }
        }
        // DynamicOptionsProvider & EntityQuery explicit witnesses on query structs
        for t in ["SystemEntityQuery", "UniqueAppEntityProvider", "_TransientAppEntityQuery", "_UniqueEntityProvider", "_RawRepresentableStringQuery"] {
            if let r = c.range(of: "public struct \(t)<[^>]+>: DynamicOptionsProvider, EntityQuery,", options: .regularExpression) {
                if let brace = c[r.upperBound...].firstIndex(of: "{") {
                    let tail = c[c.index(after: brace)...].prefix(300)
                    if !tail.contains("typealias DefaultValue =") {
                        c.insert(contentsOf: "\n    public typealias DefaultValue = A\n    public typealias Entity = A", at: c.index(after: brace))
                    }
                    if (t == "SystemEntityQuery" || t == "_RawRepresentableStringQuery") && !tail.contains("entities(matching: Swift.String) async throws -> IntentItemCollection<A>") {
                        c.insert(contentsOf: "\n    public func entities(matching: Swift.String) async throws -> IntentItemCollection<A> { fatalError() }", at: c.index(after: brace))
                    }
                    if t == "_UniqueEntityProvider" && !tail.contains("entities(for: [Any]) async throws -> [A]") {
                        c.insert(contentsOf: "\n    public func entities(for: [Any]) async throws -> [A] { return [] }", at: c.index(after: brace))
                    }
                }
            }
        }

        // Replace `defaultResolverSpecification: some Sendable` / `Any` on _IntentValue conformers
        // so Swift can infer `Specification = _DefaultResolverSpecification<Self>`.
        c = c.replacingOccurrences(
            of: "public static var defaultResolverSpecification: some Sendable { get { fatalError() } }",
            with: "public static var defaultResolverSpecification: _DefaultResolverSpecification<Self> { fatalError() }")
        c = c.replacingOccurrences(
            of: "public static var defaultResolverSpecification: Any { get { fatalError() } }",
            with: "public static var defaultResolverSpecification: _DefaultResolverSpecification<Self> { fatalError() }")

        // 1c. IntentItemCollection<A>: ResultsCollection requires A: _IntentValue and Result = A.
        c = c.replacingOccurrences(
            of: "public struct IntentItemCollection<A>: ResultsCollection {",
            with: "public struct IntentItemCollection<A: _IntentValue>: ResultsCollection {\n    public typealias Result = A")

        // 1d. EmptySnippetIntent: AppIntent requires PerformResult.
        if !c.contains("public struct EmptySnippetIntent: AppIntent, PersistentlyIdentifiable, SnippetIntent, _SupportsAppDependencies {\n    public typealias PerformResult") {
            c = c.replacingOccurrences(
                of: "public struct EmptySnippetIntent: AppIntent, PersistentlyIdentifiable, SnippetIntent, _SupportsAppDependencies {",
                with: "public struct EmptySnippetIntent: AppIntent, PersistentlyIdentifiable, SnippetIntent, _SupportsAppDependencies {\n    public typealias PerformResult = Never")
        }

        // 1e. EntityQueryComparatorBuilder / EntityQueryPropertyDeclarationBuilder generic params.
        c = c.replacingOccurrences(
            of: "public static func buildExpression(_ arg1: EntityQueryComparator<C, D, D, E>) -> AnyEntityQueryComparator<Any, Any, C, D, E> { fatalError() }",
            with: "public static func buildExpression<C, D, E>(_ arg1: EntityQueryComparator<C, D, D, E>) -> AnyEntityQueryComparator<Any, Any, C, D, E> { fatalError() }")
        c = c.replacingOccurrences(
            of: "public static func buildExpression(_ arg1: EntityQueryComparator<C, D, Any, E>) -> AnyEntityQueryComparator<Any, Any, C, D, E> where D: ExpressibleByNilLiteral { fatalError() }",
            with: "public static func buildExpression<C, D, E>(_ arg1: EntityQueryComparator<C, D, Any, E>) -> AnyEntityQueryComparator<Any, Any, C, D, E> where D: ExpressibleByNilLiteral { fatalError() }")
        c = c.replacingOccurrences(
            of: "public static func buildBlock(_ arg1: AnyEntityQueryComparator<A, B, C, D, E>...) -> [AnyEntityQueryComparator<A, B, C, D, E>] { return [] }",
            with: "public static func buildBlock<A, B, C, D, E>(_ arg1: AnyEntityQueryComparator<A, B, C, D, E>...) -> [AnyEntityQueryComparator<A, B, C, D, E>] { return [] }")
        c = c.replacingOccurrences(
            of: "public static func buildBlock(_ arg1: EntityQueryPropertyDeclaration<A, B>...) -> [EntityQueryPropertyDeclaration<A, B>] { return [] }",
            with: "public static func buildBlock<A, B>(_ arg1: EntityQueryPropertyDeclaration<A, B>...) -> [EntityQueryPropertyDeclaration<A, B>] { return [] }")

        // 1f. Add any missing double-letter generic params (AB1..ZZ1) referenced in init/func signatures.
        c = addMissingDoubleLetterGenericParams(c)

        // 2. AppSchema & AssistantSchemas marker conformances (idempotent).
        if !c.contains("extension AppSchema.Intent: AppSchemaIntent {}") {
            c += """

            extension AppSchema.Intent: AppSchemaIntent {}
            extension AppSchema.Entity: AppSchemaEntity {}
            extension AppSchema.Enum: AppSchemaEnum {}
            extension AssistantSchemas.IntentSchema: AssistantSchemas.Intent {}
            extension AssistantSchemas.EntitySchema: AssistantSchemas.Entity {}
            extension AssistantSchemas.EnumSchema: AssistantSchemas.Enum {}
            """
        }

        // 3. IntentValueContainer.ConversionContext stub (idempotent).
        if !c.contains("extension IntentValueContainer {\n    public struct ConversionContext") {
            c += "\nextension IntentValueContainer {\n    public struct ConversionContext: Hashable, Sendable {}\n}\n"
        }

        // 4. Hashable & Specification generic arity fixes.
        c = c.replacingOccurrences(of: "[Any : DisplayRepresentation]", with: "[AnyHashable : DisplayRepresentation]")
        c = c.replacingOccurrences(of: "Set<Any>", with: "Set<AnyHashable>")
        c = c.replacingOccurrences(of: ".Specification<Any, Any>", with: ".Specification<Any>")

        // 5. Strip unused method generic params (and drop duplicate stripped inits).
        c = stripUnusedAppIntentsGenericParams(c)
        return c
    }

    private static func addMissingDoubleLetterGenericParams(_ code: String) -> String {
        guard let dblRegex = try? NSRegularExpression(pattern: "\\b([A-Z]{2}1)\\b", options: []),
              let hdrRegex = try? NSRegularExpression(pattern: "(?:func\\s+[A-Za-z0-9_`]+|init)<([A-Za-z0-9_,\\s]+)>", options: []) else {
            return code
        }
        return code.components(separatedBy: "\n").map { line in
            guard line.contains("init<") || line.contains("public func ") else { return line }
            let nsLine = line as NSString
            let matches = dblRegex.matches(in: line, options: [], range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { return line }
            var extras = [String]()
            var seen = Set<String>()
            for m in matches {
                if let r = Range(m.range(at: 1), in: line) {
                    let tok = String(line[r])
                    if seen.insert(tok).inserted { extras.append(tok) }
                }
            }
            if let hm = hdrRegex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: nsLine.length)),
               let listRange = Range(hm.range(at: 1), in: line) {
                let existing = Set(String(line[listRange]).components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) })
                let toAdd = extras.filter { !existing.contains($0) }
                guard !toAdd.isEmpty else { return line }
                var updated = line
                updated.insert(contentsOf: ", " + toAdd.joined(separator: ", "), at: listRange.upperBound)
                return updated
            } else if let parenRange = line.range(of: "(") {
                var updated = line
                updated.insert(contentsOf: "<\(extras.joined(separator: ", "))>", at: parenRange.lowerBound)
                return updated
            }
            return line
        }.joined(separator: "\n")
    }

    private static func stripUnusedAppIntentsGenericParams(_ code: String) -> String {
        guard let headerRegex = try? NSRegularExpression(
            pattern: "(?:func\\s+[A-Za-z0-9_`]+|init)<([A-Za-z0-9_,\\s]+)>", options: []) else {
            return code
        }
        let lines = code.components(separatedBy: "\n")
        func splitTopLevelCommas(_ s: String) -> [String] {
            var parts = [String]()
            var current = ""
            var depth = 0
            for ch in s {
                if ch == "<" || ch == "(" || ch == "[" { depth += 1 }
                else if ch == ">" || ch == ")" || ch == "]" { if depth > 0 { depth -= 1 } }
                if ch == "," && depth == 0 {
                    parts.append(current)
                    current = ""
                } else {
                    current.append(ch)
                }
            }
            if !current.isEmpty { parts.append(current) }
            return parts
        }
        func normalizeInitSig(_ s: String) -> String {
            var k = s.components(separatedBy: " {").first?.trimmingCharacters(in: .whitespaces) ?? s
            k = k.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            k = k.replacingOccurrences(of: "\\b[A-Z]1\\b", with: "T1", options: .regularExpression)
            return k
        }
        var unstrippedInits = Set<String>()
        var tmpStack = [String]()
        var tmpDepth = 0
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("public init") || t.hasPrefix("public convenience init") || t.hasPrefix("required public init") {
                unstrippedInits.insert("\(tmpDepth)::\(tmpStack.last ?? "")::\(normalizeInitSig(t))")
            }
            if t.hasSuffix("{") && (t.hasPrefix("extension ") || t.hasPrefix("public struct ") || t.hasPrefix("public class ") || t.hasPrefix("@_fixed_layout")) {
                tmpStack.append(t)
            }
            for ch in line {
                if ch == "{" { tmpDepth += 1 }
                else if ch == "}" {
                    tmpDepth = max(0, tmpDepth - 1)
                    if !tmpStack.isEmpty && tmpDepth < tmpStack.count { tmpStack.removeLast() }
                }
            }
        }
        var strippedInitHeadersByScope = [Int: Set<String>]()
        var blockStack = [String]()
        var scopeDepth = 0
        var output = [String]()
        output.reserveCapacity(lines.count)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix("{") && (trimmed.hasPrefix("extension ") || trimmed.hasPrefix("public struct ") || trimmed.hasPrefix("public class ") || trimmed.hasPrefix("@_fixed_layout")) {
                blockStack.append(trimmed)
            }
            var processed = line
            var wasStripped = false
            if (line.contains("init<") || line.contains("public func ")) && !line.contains("~Copyable") {
                let nsLine = line as NSString
                if let m = headerRegex.firstMatch(in: line, options: [], range: NSRange(location: 0, length: nsLine.length)),
                   let listRange = Range(m.range(at: 1), in: line),
                   let angleStart = line.range(of: "<", range: line.startIndex..<listRange.lowerBound)?.lowerBound,
                   let angleEnd = line.range(of: ">", range: listRange.upperBound..<line.endIndex)?.upperBound {
                    let fullRange = angleStart..<angleEnd
                    let params = String(line[listRange])
                        .components(separatedBy: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    let afterFull = String(line[fullRange.upperBound...])
                    let restBeforeWhere: String
                    if let whereIdx = afterFull.range(of: " where ") {
                        restBeforeWhere = String(line[..<fullRange.lowerBound]) + String(afterFull[..<whereIdx.lowerBound])
                    } else {
                        restBeforeWhere = String(line[..<fullRange.lowerBound]) + afterFull
                    }
                    let kept = params.filter { p in
                        guard p.count <= 3, p.range(of: "^[A-Z][0-9]*$", options: .regularExpression) != nil else {
                            return true
                        }
                        return restBeforeWhere.containsWord(p)
                    }
                    if kept.count != params.count {
                        wasStripped = true
                        let dropped = Set(params).subtracting(kept)
                        var updated = line
                        let replacement = kept.isEmpty ? "" : "<\(kept.joined(separator: ", "))>"
                        updated.replaceSubrange(fullRange, with: replacement)
                        if !dropped.isEmpty,
                           let whereIdx = updated.range(of: " where "),
                           let braceIdx = updated.range(of: " {", range: whereIdx.upperBound..<updated.endIndex) {
                            let clauseStr = String(updated[whereIdx.upperBound..<braceIdx.lowerBound])
                            let clauses = splitTopLevelCommas(clauseStr)
                                .map { $0.trimmingCharacters(in: .whitespaces) }
                                .filter { cl in !cl.isEmpty && !dropped.contains(where: { cl.containsWord($0) }) }
                            let newWhere = clauses.isEmpty ? "" : " where " + clauses.joined(separator: ", ")
                            updated.replaceSubrange(whereIdx.lowerBound..<braceIdx.lowerBound, with: newWhere)
                        }
                        processed = updated
                    }
                }
            }
            if trimmed.hasPrefix("public init") || trimmed.hasPrefix("public convenience init") || trimmed.hasPrefix("required public init") {
                let sigKey = normalizeInitSig(processed)
                let fullKey = "\(scopeDepth)::\(blockStack.last ?? "")::\(sigKey)"
                var seen = strippedInitHeadersByScope[scopeDepth] ?? Set<String>()
                if wasStripped && (seen.contains(sigKey) || unstrippedInits.contains(fullKey)) {
                    continue
                }
                seen.insert(sigKey)
                strippedInitHeadersByScope[scopeDepth] = seen
            }
            output.append(processed)
            for ch in processed {
                if ch == "{" { scopeDepth += 1 }
                else if ch == "}" {
                    strippedInitHeadersByScope.removeValue(forKey: scopeDepth)
                    scopeDepth = max(0, scopeDepth - 1)
                    if !blockStack.isEmpty && scopeDepth < blockStack.count { blockStack.removeLast() }
                }
            }
        }
        return output.joined(separator: "\n")
    }
}
