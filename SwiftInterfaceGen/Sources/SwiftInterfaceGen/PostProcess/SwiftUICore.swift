import Foundation

extension SwiftInterfaceGen {
    static func postProcessSwiftUICore(_ code: String, parser: Parser) -> String {
        var c = code

        // 1. Additional system imports (idempotent).
        // Note: main.swift emits auto-imports AFTER postProcess() returns, so prepend directly.
        // AppKit cannot be imported here (circular dependency with SwiftUICore); NS* types are stubbed below.
        for mod in ["QuartzCore", "CoreText"] {
            if !c.contains("import \(mod)\n") {
                c = "import \(mod)\n" + c
            }
        }

        // 2. ObjC -> Swift renames (preserve synthesized `__C_*` stub names).
        c = c.replacingOccurrences(of: "NSCalendarUnit", with: "NSCalendar.Unit")
        c = c.replacingOccurrences(of: "__C_NSCalendar.Unit", with: "__C_NSCalendarUnit")
        c = c.replacingOccurrences(of: "NSFormatter", with: "Formatter")
        c = c.replacingOccurrences(of: "CGFontRef", with: "CGFont")
        c = c.replacingOccurrences(of: "CGDataConsumerRef", with: "CGDataConsumer")
        c = c.replacingOccurrences(of: "CTFontDescriptorRef", with: "CTFontDescriptor")
        c = c.replacingOccurrences(of: "CTLineRef", with: "CTLine")
        c = c.replacingOccurrences(of: "CGPDFPageRef", with: "CGPDFPage")
        c = c.replacingOccurrences(of: "CGGradientRef", with: "CGGradient")

        // 3. Unqualified `Type` in Platform*Definition classes.
        c = c.replacingOccurrences(of: ": Type?", with: ": Any.Type?")
        c = c.replacingOccurrences(of: "-> Type?", with: "-> Any.Type?")
        c = c.replacingOccurrences(of: "(_ arg1: Type, ", with: "(_ arg1: Any.Type, ")
        c = c.replacingOccurrences(of: "(_ arg1: Type)", with: "(_ arg1: Any.Type)")

        // 4. Out-of-scope `A` / `A.Body` / `makeChildView`.
        c = c.replacingOccurrences(
            of: "public var body: A.Body { get { fatalError() } }",
            with: "public var body: Never { get { fatalError() } }")
        c = c.replacingOccurrences(
            of: "public func body(content: _ViewModifier_Content<A>) -> A.Body { fatalError() }",
            with: "public func body(content: _ViewModifier_Content<Self>) -> Never { fatalError() }")
        c = c.replacingOccurrences(
            of: "public func body(content: PlaceholderContentView<A>, phase: TransitionPhase) -> A.Body { fatalError() }",
            with: "public func body(content: PlaceholderContentView<Self>, phase: TransitionPhase) -> Never { fatalError() }")
        c = c.replacingOccurrences(
            of: "public func body(children: _VariadicView_Children) -> A.Body { fatalError() }",
            with: "public func body(children: _VariadicView_Children) -> Never { fatalError() }")
        c = c.replacingOccurrences(
            of: "public static func _makeGesture(gesture: _GraphValue<A>, inputs: _GestureInputs) -> _GestureOutputs<Any> { fatalError() }",
            with: "public static func _makeGesture(gesture: _GraphValue<Self>, inputs: _GestureInputs) -> _GestureOutputs<Self.Value> { fatalError() }")
        // Drop colliding `_makeGesture(gesture: _GraphValue<Self>, ...)` inside EitherGesture/ExclusiveGesture/SimultaneousGesture
        c = c.replacingOccurrences(
            of: "    public static func _makeGesture(gesture: _GraphValue<Self>, inputs: _GestureInputs) -> _GestureOutputs<Self.Value> { fatalError() }\n    public static func _makeGesture(gesture: _GraphValue<",
            with: "    public static func _makeGesture(gesture: _GraphValue<")
        // Fix duplicate `body(content: _ViewModifier_Content<Self>)` inside EmptyModifier
        c = c.replacingOccurrences(
            of: "    public func body(content: _ViewModifier_Content<EmptyModifier>) -> Never { fatalError() }\n    public static func _makeView(modifier: _GraphValue<EmptyModifier>, inputs: _ViewInputs, body: @escaping (_Graph, _ViewInputs) -> _ViewOutputs) -> _ViewOutputs { fatalError() }\n    public func body(content: _ViewModifier_Content<Self>) -> Never { fatalError() }",
            with: "    public func body(content: _ViewModifier_Content<EmptyModifier>) -> Never { fatalError() }\n    public static func _makeView(modifier: _GraphValue<EmptyModifier>, inputs: _ViewInputs, body: @escaping (_Graph, _ViewInputs) -> _ViewOutputs) -> _ViewOutputs { fatalError() }")
        // Fix makeChildView/makeChildViewList without shadowing outer generic param `A`
        c = c.replacingOccurrences(
            of: "public func makeChildView(metadata: Any, view: AttributeGraph.Attribute<A>,",
            with: "public func makeChildView<Child>(metadata: Any, view: AttributeGraph.Attribute<Child>,")
        c = c.replacingOccurrences(
            of: "public func makeChildViewList(metadata: Any, view: AttributeGraph.Attribute<A>,",
            with: "public func makeChildViewList<Child>(metadata: Any, view: AttributeGraph.Attribute<Child>,")

        // 5. `~Copyable` in where clauses, `acceptsAny` pack expansion, `AnimatableValues`,
        //    `Anchor.Source`, `KeyframeTrackContentBuilder.Conditional`, `static let typeCache`, `Set<Any>`.
        c = c.replacingOccurrences(of: ",  GenericA: ~Copyable", with: "")
        c = c.replacingOccurrences(of: ", GenericA: ~Copyable", with: "")
        c = c.replacingOccurrences(
            of: "acceptsAny<GenericA>(_ arg1: repeat GenericA.Type) -> Swift.Bool where GenericA: StyleContext",
            with: "acceptsAny<each GenericA>(_ arg1: repeat (each GenericA).Type) -> Swift.Bool where repeat each GenericA: StyleContext")
        c = c.replacingOccurrences(
            of: "AnimatableValues<A, B, C, D, E, F, G, H, I, J, K, L>",
            with: "Self")
        c = c.replacingOccurrences(
            of: "public struct Source<B>: Codable, Hashable, @unchecked Sendable {",
            with: "public struct Source: Codable, Hashable, @unchecked Sendable {")
        c = c.replacingOccurrences(
            of: "public struct Conditional<B>: KeyframeTrackContent {",
            with: "public struct Conditional<X, Y, Z>: KeyframeTrackContent {")
        c = c.replacingOccurrences(
            of: "public func _resolve(into: inout _ResolvedKeyframeTrackContent<B>) -> () {}",
            with: "public func _resolve(into: inout _ResolvedKeyframeTrackContent<Never>) -> () {}")
        c = c.replacingOccurrences(
            of: "public static let typeCache: Mutex<[ObjectIdentifier : TupleTypeDescription<StyleContextDescriptor>]>\n",
            with: "public static let typeCache: Mutex<[ObjectIdentifier : TupleTypeDescription<StyleContextDescriptor>]> = Mutex([:])\n")
        c = c.replacingOccurrences(
            of: "public static let typeCache: Mutex<[ObjectIdentifier : TupleTypeDescription<ViewDescriptor>]>\n",
            with: "public static let typeCache: Mutex<[ObjectIdentifier : TupleTypeDescription<ViewDescriptor>]> = Mutex([:])\n")
        c = c.replacingOccurrences(
            of: "public static let typeCache: Mutex<[ObjectIdentifier : TupleTypeDescription<GestureDescriptor>]>\n",
            with: "public static let typeCache: Mutex<[ObjectIdentifier : TupleTypeDescription<GestureDescriptor>]> = Mutex([:])\n")
        c = c.replacingOccurrences(
            of: "public static let typeCache: Mutex<[ObjectIdentifier : TupleTypeDescription<GestureModifierDescriptor>]>\n",
            with: "public static let typeCache: Mutex<[ObjectIdentifier : TupleTypeDescription<GestureModifierDescriptor>]> = Mutex([:])\n")
        c = c.replacingOccurrences(of: "Set<Any>", with: "Set<AnyHashable>")
        c = c.replacingOccurrences(of: "Set<Any?>", with: "Set<AnyHashable?>")
        c = c.replacingOccurrences(of: "[Any : Any]", with: "[AnyHashable : Any]")
        c = c.replacingOccurrences(of: "InlineCache<3, ProposedViewSize, CGSize>", with: "InlineCache<Swift.Int, ProposedViewSize, CGSize>")
        c = c.replacingOccurrences(of: "A.SetAlgebra.Element", with: "AnyHashable")
        c = c.replacingOccurrences(of: "public func zip<GenericA>(with: Binding<A>) -> Binding<A> { fatalError() }", with: "public func zip<GenericA>(with: Binding<GenericA>) -> Binding<(A, GenericA)> { fatalError() }")
        c = c.replacingOccurrences(of: "public struct ConcatenatedCollection<A: Swift.Sequence, B>: Collection, Sequence {", with: "public struct ConcatenatedCollection<A: Swift.Collection, B: Swift.Collection>: Collection, Sequence {")
        c = c.replacingOccurrences(
            of: "public init(style: A, configuration: ReorderableStyleConfiguration<C, D>, content: ForEach<B, C, E>) { fatalError() }",
            with: "public init(style: A, configuration: ReorderableStyleConfiguration<C, D>, content: ForEach<B, C, E>) where B: Swift.Collection { fatalError() }")
        c = c.replacingOccurrences(of: "case ranges(_: RangeSet<A>)", with: "case ranges(_: RangeSet<Swift.Int>)")
        c = c.replacingOccurrences(of: "public struct WhitespaceRemovingFormatStyle<A, B>:", with: "public struct WhitespaceRemovingFormatStyle<A: FormatStyle, B>:")
        c = c.replacingOccurrences(of: "TupleDefinition<A, B>", with: "TupleDefinition<A, repeat each B>")
        c = c.replacingOccurrences(of: "public subscript(dynamicMember arg1: KeyPath<A, B>) -> B.Value?", with: "public subscript<K: AttributedStringKey>(dynamicMember arg1: KeyPath<A, K>) -> K.Value?")
        c = c.replacingOccurrences(of: "public subscript(dynamicMember arg1: KeyPath<A1, B>) -> B.Value?", with: "public subscript<K: AttributedStringKey>(dynamicMember arg1: KeyPath<A1, K>) -> K.Value?")
        c = c.replacingOccurrences(of: "public subscript(dynamicMember arg1: KeyPath<AttributeDynamicLookup, B>) -> B.Value?", with: "public subscript<K: AttributedStringKey>(dynamicMember arg1: KeyPath<AttributeDynamicLookup, K>) -> K.Value?")
        c = c.replacingOccurrences(of: "public var content: (A.Content) -> B { get { fatalError() } set {} }", with: "public var content: (Any) -> B { get { fatalError() } set {} }")
        c = c.replacingOccurrences(of: "public enum SelectionRanges<A: Hashable>:", with: "public enum SelectionRanges<A: Hashable & Comparable>:")
        c = c.replacingOccurrences(of: "public struct TupleDefinition<A, each B>: AttributedTextFormattingDefinition {", with: "public struct TupleDefinition<A: AttributeScope, each B>: AttributedTextFormattingDefinition {\n        public typealias Scope = A")
        c = c.replacingOccurrences(of: "public struct ValueConstraint<A, B>: Hashable, AttributedTextFormattingDefinition, AttributedTextValueConstraint {", with: "public struct ValueConstraint<A: AttributeScope, B: AttributedStringKey>: Hashable, AttributedTextFormattingDefinition, AttributedTextValueConstraint {\n        public typealias Scope = A\n        public typealias AttributeKey = B")
        c = c.replacingOccurrences(of: "indirect case first(_: A.Value)", with: "indirect case first(_: Any)")
        c = c.replacingOccurrences(of: "indirect case second(_: B.Value)", with: "indirect case second(_: Any)")
        c = c.replacingOccurrences(of: "public var shape: A.Content { get { fatalError() } }", with: "public var shape: Never { get { fatalError() } }")
        c = c.replacingOccurrences(of: "public init(for: A, content: @escaping (A.Content) -> B, source: () -> C)", with: "public init(for: A, content: @escaping (Any) -> B, source: () -> C)")
        c = c.replacingOccurrences(of: "public subscript(_ arg1: B.Type) -> B.Value? { get { return nil } set {} }", with: "public subscript(_ arg1: B.Type) -> Any? { get { return nil } set {} }")
        c = c.replacingOccurrences(of: "public struct ReorderableValue<A, B, C, D, E>: Codable, Hashable, @unchecked Sendable {", with: "public struct ReorderableValue<A, B: Swift.Collection, C, D, E>: Codable, Hashable, @unchecked Sendable {")
        c = c.replacingOccurrences(of: "public enum SelectionRanges<A>:", with: "public enum SelectionRanges<A: Comparable>:")
        c = c.replacingOccurrences(of: "public struct SelectionRanges<A>:", with: "public struct SelectionRanges<A: Comparable>:")
        c = c.replacingOccurrences(of: "public func `as`<GenericA>(_ arg1: GenericA.Type) -> GenericA? { return nil }", with: "public func `as`<GenericA>(_ arg1: GenericA.Type) -> GenericA? { return nil }")
        c = c.replacingOccurrences(of: " -> A.Content {", with: " -> Never {")
        c = c.replacingOccurrences(of: ": A.Content { get", with: ": Never { get")
        // Drop colliding `_makeGesture(gesture: _GraphValue<Self>, ...)` inside SimultaneousGesture / SequenceGesture / ExclusiveGesture too
        c = c.replacingOccurrences(
            of: "    public static func _makeGesture(gesture: _GraphValue<Self>, inputs: _GestureInputs) -> _GestureOutputs<Self.Value> { fatalError() }\n    public static func _makeGesture(gesture: _GraphValue<",
            with: "    public static func _makeGesture(gesture: _GraphValue<")
        // Also handle when the concrete `_makeGesture` line precedes the `Self` one (SimultaneousGesture)
        c = c.replacingOccurrences(
            of: "    public static func _makeGesture(gesture: _GraphValue<ExclusiveGesture<A, B>>, inputs: _GestureInputs) -> _GestureOutputs<ExclusiveGesture<A, B>.Value> { fatalError() }\n",
            with: "")
        c = c.replacingOccurrences(
            of: "    public static func _makeGesture(gesture: _GraphValue<SimultaneousGesture<A, B>>, inputs: _GestureInputs) -> _GestureOutputs<SimultaneousGesture<A, B>.Value> { fatalError() }\n",
            with: "")
        c = c.replacingOccurrences(
            of: "    public static func _makeGesture(gesture: _GraphValue<EitherGesture<A, B>>, inputs: _GestureInputs) -> _GestureOutputs<EitherGesture<A, B>.Value> { fatalError() }\n",
            with: "")
        c = c.replacingOccurrences(of: "id: Atomic<UInt32>", with: "id: borrowing Atomic<UInt32>")
        c = c.replacingOccurrences(of: "Calendar.Component.Magnitude", with: "Swift.Int")
        c = c.replacingOccurrences(
            of: "var precisionTransition: TimeDataFormatting.FormatTransition<Any> { get }",
            with: "var precisionTransition: TimeDataFormatting.FormatTransition<Self.FormatInput> { get }")
        c = c.replacingOccurrences(
            of: "init(transform: @escaping (repeat Any) -> B, edge: Edge,",
            with: "init(transform: @escaping (repeat each A) -> B, edge: Edge,")
        c = c.replacingOccurrences(
            of: "_InsetPreferenceModifier<A, B>",
            with: "_InsetPreferenceModifier<repeat each A, B>")
        c = c.replacingOccurrences(
            of: "    public var archivedBody: Any { get { fatalError() } }\n",
            with: "    public var archivedBody: Never { get { fatalError() } }\n")
        c = c.replacingOccurrences(
            of: "public struct _GeometryActionModifier<A>: GeometryActionProvider,",
            with: "public struct _GeometryActionModifier<A: Equatable>: GeometryActionProvider,")
        c = c.replacingOccurrences(
            of: "public struct _GeometryActionModifier2<A>: GeometryActionProvider,",
            with: "public struct _GeometryActionModifier2<A: Equatable>: GeometryActionProvider,")
        c = c.replacingOccurrences(
            of: "public struct Resolvable<A, B>: Codable, Hashable, ResolvableStringAttribute, ResolvableStringAttributeRepresentation, TimelineSchedule {",
            with: "public struct Resolvable<A, B: Foundation.FormatStyle>: Codable, Hashable, ResolvableStringAttribute, ResolvableStringAttributeRepresentation, TimelineSchedule {")
        // Fix duplicate `GenericA` / `A` shadowing in IDView and RangeSet in Selection
        c = c.replacingOccurrences(
            of: "public struct IDView<A, B>: DynamicView, View {",
            with: "public struct IDView<A: Hashable, B: View>: DynamicView, View {\n    public typealias ID = A\n    public typealias Content = B")
        c = c.replacingOccurrences(
            of: "public struct Selection<A>:",
            with: "public struct Selection<A: Comparable>:")
        // Fix `AnyDefinition`, `EmptyDefinition`, `TupleDefinition`, `ValueConstraint`
        c = c.replacingOccurrences(
            of: "public struct EmptyDefinition<A>: AttributedTextFormattingDefinition {",
            with: "public struct EmptyDefinition<A: AttributeScope>: AttributedTextFormattingDefinition {\n    public typealias Scope = A")
        c = c.replacingOccurrences(
            of: "public struct AnyDefinition<A>: AttributedTextFormattingDefinition {",
            with: "public struct AnyDefinition<A: AttributeScope>: AttributedTextFormattingDefinition {\n    public typealias Scope = A")
        c = c.replacingOccurrences(
            of: "public struct TupleDefinition<A, repeat each B>: AttributedTextFormattingDefinition {",
            with: "public struct TupleDefinition<A: AttributeScope, repeat each B>: AttributedTextFormattingDefinition {\n    public typealias Scope = A")
        c = c.replacingOccurrences(
            of: "public struct ValueConstraint<A, B>: AttributedTextFormattingDefinition, AttributedTextValueConstraint {",
            with: "public struct ValueConstraint<A: AttributeScope, B: AttributedStringKey>: AttributedTextFormattingDefinition, AttributedTextValueConstraint {\n    public typealias Scope = A\n    public typealias AttributeKey = B")
        // Fix `AccessibilityActionStorage`, `ArchivedViewInput`, `TagValueTraitKey`, `KeyframeTrack`
        c = c.replacingOccurrences(
            of: "public struct AccessibilityActionStorage<A>: Equatable, AccessibilityActionHandler {",
            with: "public struct AccessibilityActionStorage<A: AccessibilityAction>: Equatable, AccessibilityActionHandler {\n    public typealias Action = A")
        c = c.replacingOccurrences(
            of: "public struct AccessibilityActionReference<A>: Equatable, AccessibilityActionHandler {",
            with: "public struct AccessibilityActionReference<A: AccessibilityAction>: Equatable, AccessibilityActionHandler {\n    public typealias Action = A")
        c = c.replacingOccurrences(
            of: "public struct AnyKeyframes<A>: Keyframes {",
            with: "public struct AnyKeyframes<A>: Keyframes {\n    public typealias Value = Never\n    public typealias Body = Never")
        c = c.replacingOccurrences(
            of: "public struct KeyframeTrack<A, B, C>: Keyframes {",
            with: "public struct KeyframeTrack<A, B, C>: Keyframes {\n    public typealias Value = Never\n    public typealias Body = Never")
        c = c.replacingOccurrences(
            of: "public struct FillShapeView<A, B, C>: ShapeView {",
            with: "public struct FillShapeView<A: Shape, B: ShapeStyle, C>: ShapeView {\n    public typealias Content = A")
        c = c.replacingOccurrences(
            of: "public struct StrokeShapeView<A, B, C>: ShapeView {",
            with: "public struct StrokeShapeView<A: Shape, B: ShapeStyle, C>: ShapeView {\n    public typealias Content = A")
        c = c.replacingOccurrences(
            of: "public struct StrokeBorderShapeView<A, B, C>: ShapeView {",
            with: "public struct StrokeBorderShapeView<A: InsettableShape, B: ShapeStyle, C>: ShapeView {\n    public typealias Content = A")
        c = c.replacingOccurrences(
            of: "public struct _ShapeView<A, B>: ShapeView {",
            with: "public struct _ShapeView<A: Shape, B: ShapeStyle>: ShapeView {\n    public typealias Content = A")
        // Ensure idempotency of inserted typealiases
        c = c.replacingOccurrences(
            of: "\n    public typealias Action = A\n    public typealias Action = A",
            with: "\n    public typealias Action = A")
        c = c.replacingOccurrences(
            of: "\n    public typealias Content = A\n    public typealias Content = A",
            with: "\n    public typealias Content = A")
        c = c.replacingOccurrences(
            of: "\n    public typealias Scope = A\n    public typealias Scope = A",
            with: "\n    public typealias Scope = A")
        c = c.replacingOccurrences(
            of: "\n    public typealias Value = Never\n    public typealias Body = Never\n    public typealias Value = Never\n    public typealias Body = Never",
            with: "\n    public typealias Value = Never\n    public typealias Body = Never")
        c = c.replacingOccurrences(
            of: "\n    public typealias ID = A\n    public typealias Content = B\n    public typealias ID = A\n    public typealias Content = B",
            with: "\n    public typealias ID = A\n    public typealias Content = B")
        c = c.replacingOccurrences(
            of: "\n    public typealias AttributeKey = B\n    public typealias AttributeKey = B",
            with: "\n    public typealias AttributeKey = B")

        // Pass 5: Idempotent per-type witness injections for remaining conformances.
        c = replaceInType(c, header: "public struct AccessibilityActionStorage<A: AccessibilityAction>: Equatable, AccessibilityActionHandler {", target: "    public var action: Any { get { fatalError() } }\n", with: "")
        c = injectAfterBrace(c, header: "public struct AccessibilityActionStorage<A: AccessibilityAction>: Equatable, AccessibilityActionHandler {", marker: "var action: A", insert: "    public var action: A { fatalError() }")
        c = replaceInType(c, header: "public struct AccessibilityActionReference<A: AccessibilityAction>: Equatable, AccessibilityActionHandler {", target: "    public var action: Any { get { fatalError() } }\n", with: "")
        c = injectAfterBrace(c, header: "public struct AccessibilityActionReference<A: AccessibilityAction>: Equatable, AccessibilityActionHandler {", marker: "var action: A", insert: "    public var action: A { fatalError() }")

        c = replaceInType(
            c,
            header: "public struct _GeometryActionModifier<A: Equatable>: GeometryActionProvider,",
            target: "    public func value(geometry: GeometryProxy) -> Any { fatalError() }\n",
            with: "")

        for t in [
            "public struct AccessibilityBoundedNumber: Codable, Equatable, AccessibilityValue {",
            "public enum AccessibilityDisclosureValue: UInt8, Codable, Hashable, RawRepresentable, AccessibilityValue {",
            "public struct AccessibilityEmptyValue: Codable, Equatable, AccessibilityValue {",
            "public struct AccessibilityNumber: Codable, Equatable, ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral, AccessibilityValue {",
            "public struct AccessibilityProgressValue: Codable, Equatable, AccessibilityValue {",
            "public struct AccessibilitySliderValue: Codable, Equatable, AccessibilityValue {",
            "public struct AccessibilitySliderValue: Codable, Equatable, AccessibilityValue, AccessibilityValueByProxy {",
            "public struct AccessibilityStepperValue: Codable, Equatable, AccessibilityValue {",
            "public struct AccessibilityStepperValue: Codable, Equatable, AccessibilityValue, AccessibilityValueByProxy {",
            "public struct AccessibilityToggleValue: Codable, Equatable, AccessibilityValue {",
        ] {
            c = replaceInType(c, header: t, target: "    public var maxValue: Any? { get { return nil } }\n", with: "")
            c = replaceInType(c, header: t, target: "    public var minValue: Any? { get { return nil } }\n", with: "")
            c = replaceInType(c, header: t, target: "    public var step: Any? { get { return nil } }\n", with: "")
            c = replaceInType(c, header: t, target: "    public var value: Any { get { fatalError() } }\n", with: "")
            c = injectAfterBrace(c, header: t, marker: "typealias PlatformValue = _StubAccessibilityPlatformSafe", insert: "    public typealias PlatformValue = _StubAccessibilityPlatformSafe\n    public var value: _StubAccessibilityPlatformSafe { fatalError() }\n    public var minValue: _StubAccessibilityPlatformSafe? { nil }\n    public var maxValue: _StubAccessibilityPlatformSafe? { nil }\n    public var step: _StubAccessibilityPlatformSafe? { nil }")
        }
        for t in [
            "public struct AccessibilitySliderValue: Codable, Equatable, AccessibilityValue, AccessibilityValueByProxy {",
            "public struct AccessibilityStepperValue: Codable, Equatable, AccessibilityValue, AccessibilityValueByProxy {",
        ] {
            c = replaceInType(c, header: t, target: "    public var base: Any { get { fatalError() } }\n", with: "")
            c = injectAfterBrace(c, header: t, marker: "typealias Base = AccessibilityEmptyValue", insert: "    public typealias Base = AccessibilityEmptyValue\n    public var base: AccessibilityEmptyValue { fatalError() }")
        }
        let eqSwipeHdr = "public struct EqualWidthSwipeActionsLayout: Animatable, Layout {"
        c = replaceInType(
            c,
            header: eqSwipeHdr,
            target: "    public var animatableData: Any { get { fatalError() } set {} }\n",
            with: "")
        let eqSwipeCachePairs: [(String, String)] = [
            ("    public func updateCache(_ arg1: inout Any, subviews: LayoutSubviews) -> () {}\n",
             "    public func updateCache(_ arg1: inout Cache, subviews: LayoutSubviews) -> () {}\n"),
            ("    public func spacing(subviews: LayoutSubviews, cache: inout Any) -> ViewSpacing { fatalError() }\n",
             "    public func spacing(subviews: LayoutSubviews, cache: inout Cache) -> ViewSpacing { fatalError() }\n"),
            ("    public func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Any) -> CGSize { fatalError() }\n",
             "    public func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Cache) -> CGSize { fatalError() }\n"),
            ("    public func placeSubviews(in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Any) -> () {}\n",
             "    public func placeSubviews(in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Cache) -> () {}\n"),
            ("    public func explicitAlignment(of: HorizontalAlignment, in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Any) -> CGFloat? { return nil }\n",
             "    public func explicitAlignment(of: HorizontalAlignment, in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Cache) -> CGFloat? { return nil }\n"),
            ("    public func explicitAlignment(of: VerticalAlignment, in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Any) -> CGFloat? { return nil }\n",
             "    public func explicitAlignment(of: VerticalAlignment, in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Cache) -> CGFloat? { return nil }\n"),
        ]
        if let hdrRange = c.range(of: eqSwipeHdr),
           let braceIdx = c[hdrRange.lowerBound...].firstIndex(of: "{") {
            let afterBrace = c.index(after: braceIdx)
            let endIdx = matchingCloseBrace(in: c, afterOpenBrace: afterBrace)
            var body = String(c[afterBrace..<endIdx])
            var changed = false
            for (anyLine, cacheLine) in eqSwipeCachePairs {
                guard body.contains(anyLine) else { continue }
                let trimmedCache = cacheLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if body.contains(trimmedCache) {
                    body = body.replacingOccurrences(of: anyLine, with: "")
                } else {
                    body = body.replacingOccurrences(of: anyLine, with: cacheLine)
                }
                changed = true
            }
            if changed {
                c.replaceSubrange(afterBrace..<endIdx, with: body)
            }
        }

        // AnyCodableBox & CodableBoxTag
        for (hdr, tag) in [
            ("public class AnyColorBox: AnyCodableBox {", "Color.ProviderTag"),
            ("public class AnyFontBox: AnyCodableBox {", "Font.ProviderTag"),
            ("public class AnyGradientBox: AnyCodableBox {", "Gradient.ProviderTag"),
        ] {
            c = replaceInType(c, header: hdr, target: "    public var tag: Any { get { fatalError() } }\n", with: "")
            c = injectAfterBrace(c, header: hdr, marker: "typealias Tag =", insert: "    public typealias Tag = \(tag)\n    public var tag: \(tag) { fatalError() }")
        }
        for (hdr, box) in [
            ("public enum ProviderTag: Codable, CodableBoxTag {", "AnyColorBox"),
        ] {
            c = injectAfterBrace(c, header: hdr, marker: "typealias Box =", insert: "        public typealias Box = \(box)")
        }

        // CodableByProxy (Font, Text.Encapsulation, Text.LineStyle)
        for hdr in [
            "public struct Font: Hashable, CodableByProxy, Serializable {",
            "public struct Encapsulation: Hashable, CodableByProxy, Serializable {",
            "public struct LineStyle: Hashable, CodableByProxy, Serializable {",
        ] {
            c = replaceInType(c, header: hdr, target: "    public var codingProxy: Any { get { fatalError() } }\n", with: "")
            c = replaceInType(c, header: hdr, target: "        public var codingProxy: Any { get { fatalError() } }\n", with: "")
            c = replaceInType(c, header: hdr, target: "    public static func unwrap(codingProxy: Any) -> Any { fatalError() }\n", with: "")
            c = replaceInType(c, header: hdr, target: "        public static func unwrap(codingProxy: Any) -> Any { fatalError() }\n", with: "")
            c = replaceInType(c, header: hdr, target: "    public typealias CodingProxy = ", with: "    public typealias _UnusedCodingProxy = ")
            c = replaceInType(c, header: hdr, target: "        public typealias CodingProxy = ", with: "        public typealias _UnusedCodingProxy = ")
            c = replaceInType(c, header: hdr, target: "    public struct CodingProxy:", with: "    public struct _OrigCodingProxy:")
            c = replaceInType(c, header: hdr, target: "        public struct CodingProxy:", with: "        public struct _OrigCodingProxy:")
            c = replaceInType(c, header: hdr, target: "_UnusedCodingProxy = _StubCodingProxy", with: "CodingProxy = _StubCodingProxy")
            c = injectAfterBrace(c, header: hdr, marker: "typealias CodingProxy = _StubCodingProxy", insert: "    public typealias CodingProxy = _StubCodingProxy\n    public static func unwrap(codingProxy: _StubCodingProxy) -> Self { fatalError() }\n    public var codingProxy: _StubCodingProxy { fatalError() }")
        }

        // PubliclyEncodable (ToggleState, LinkDestination.Configuration)
        c = injectAfterBrace(c, header: "public enum ToggleState: UInt, CaseIterable, Codable, CustomDebugStringConvertible, Hashable, RawRepresentable, PubliclyEncodable, StronglyHashable {", marker: "var publicEncoding: PublicEncoding", insert: "    public var publicEncoding: PublicEncoding { fatalError() }")
        c = replaceInType(c, header: "public enum ToggleState: UInt, CaseIterable, Codable, CustomDebugStringConvertible, Hashable, RawRepresentable, PubliclyEncodable, StronglyHashable {", target: "    public var publicEncoding: Any { get { fatalError() } }\n", with: "")
        c = injectAfterBrace(c, header: "public struct Configuration: Codable, PubliclyEncodable {", marker: "var publicEncoding: PublicEncoding", insert: "        public var publicEncoding: PublicEncoding { fatalError() }")
        c = replaceInType(c, header: "public struct Configuration: Codable, PubliclyEncodable {", target: "        public var publicEncoding: Any { get { fatalError() } }\n", with: "")

        // AdditiveArithmetic on Edge.Corner.Style.AnimatableData & Color.ResolvedHDR._Animatable
        for hdr in [
            "public struct AnimatableData: AdditiveArithmetic, Equatable, VectorArithmetic {",
            "public struct _Animatable: AdditiveArithmetic, Equatable, VectorArithmetic {",
        ] {
            c = replaceInType(c, header: hdr, target: "        public static var zero: AnimatableData { get { fatalError() } }\n", with: "")
            c = replaceInType(c, header: hdr, target: "        public static func +(_ arg1: _OrigAnimatableData, _ arg2: _OrigAnimatableData) -> _OrigAnimatableData { fatalError() }\n", with: "")
            c = replaceInType(c, header: hdr, target: "        public static func -(_ arg1: _OrigAnimatableData, _ arg2: _OrigAnimatableData) -> _OrigAnimatableData { fatalError() }\n", with: "")
            c = replaceInType(c, header: hdr, target: "        public static func +(_ arg1: AnimatableData, _ arg2: AnimatableData) -> AnimatableData { fatalError() }\n", with: "")
            c = replaceInType(c, header: hdr, target: "        public static func -(_ arg1: AnimatableData, _ arg2: AnimatableData) -> AnimatableData { fatalError() }\n", with: "")
            c = injectAfterBrace(c, header: hdr, marker: "static var zero: Self", insert: "                public static var zero: Self { fatalError() }\n                public static func +(_ lhs: Self, _ rhs: Self) -> Self { fatalError() }\n                public static func -(_ lhs: Self, _ rhs: Self) -> Self { fatalError() }\n                public static func +=(_ lhs: inout Self, _ rhs: Self) {}\n                public static func -=(_ lhs: inout Self, _ rhs: Self) {}")
        }

        // Animatable types with `animatableData: Any` or nested `struct AnimatableData` colliding with `typealias AnimatableData`
        for hdr in [
            "public struct ConcentricRectangle: Animatable, Shape, View {",
            "public struct Style: ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral, Hashable, Animatable {",
            "public struct RoundedRectangularShapeCorners: Hashable, Animatable {",
            "public enum Kind: Equatable, Animatable {",
            "public enum Fill: Equatable, Animatable {",
        ] {
            // Remove `animatableData: Any` and rename any nested `AnimatableData` struct/enum to `_OrigAnimatableData`
            // (and update self-references `(_ lhs: AnimatableData, _ rhs: AnimatableData)` -> `_OrigAnimatableData`)
            c = replaceInType(c, header: hdr, target: "    public var animatableData: Any { get { fatalError() } set {} }\n", with: "")
            c = replaceInType(c, header: hdr, target: "public struct AnimatableData:", with: "public struct _OrigAnimatableData:")
            c = replaceInType(c, header: hdr, target: "public enum AnimatableData:", with: "public enum _OrigAnimatableData:")
            c = replaceInType(c, header: hdr, target: "public typealias AnimatableData = ", with: "public typealias _UnusedAnimatableData = ")
            c = replaceInType(c, header: hdr, target: "(_ lhs: AnimatableData, _ rhs: AnimatableData)", with: "(_ lhs: _OrigAnimatableData, _ rhs: _OrigAnimatableData)")
            c = replaceInType(c, header: hdr, target: "(_ arg1: inout AnimatableData, _ arg2: AnimatableData)", with: "(_ arg1: inout _OrigAnimatableData, _ arg2: _OrigAnimatableData)")
            c = replaceInType(c, header: hdr, target: "(_ arg1: AnimatableData, _ arg2: AnimatableData) -> AnimatableData", with: "(_ arg1: _OrigAnimatableData, _ arg2: _OrigAnimatableData) -> _OrigAnimatableData")
            c = replaceInType(c, header: hdr, target: "-> AnimatableData", with: "-> _OrigAnimatableData")
            // Restore our own `typealias AnimatableData = EmptyAnimatableData` marker if we renamed it on pass 2
            c = replaceInType(c, header: hdr, target: "_UnusedAnimatableData = EmptyAnimatableData", with: "AnimatableData = EmptyAnimatableData")
            c = injectAfterBrace(c, header: hdr, marker: "typealias AnimatableData = EmptyAnimatableData", insert: "    public typealias AnimatableData = EmptyAnimatableData\n    public var animatableData: EmptyAnimatableData { get { fatalError() } set {} }")
        }

        // Collection / BidirectionalCollection / RandomAccessCollection & Strideable
        c = injectAfterBrace(c, header: "public struct CharacterIndex: Comparable, Hashable, Strideable {", marker: "typealias Stride = Swift.Int", insert: "            public typealias Stride = Swift.Int\n            public func distance(to: CharacterIndex) -> Swift.Int { fatalError() }\n            public func advanced(by: Swift.Int) -> CharacterIndex { fatalError() }")
        for (hdr, elem) in [
            ("public struct Cluster: BidirectionalCollection, Collection, Equatable, RandomAccessCollection, Sequence {", "Swift.Int"),
            ("public struct Decorations: BidirectionalCollection, Collection, RandomAccessCollection, Sequence {", "Segment"),
            ("public struct Segment: BidirectionalCollection, Collection, RandomAccessCollection, Sequence {", "Fragment"),
            ("public struct Run: BidirectionalCollection, Collection, Equatable, RandomAccessCollection, Sequence {", "RunSlice"),
            ("public struct RunSlice: BidirectionalCollection, Collection, Equatable, RandomAccessCollection, Sequence {", "RunSlice"),
            ("public class _ViewList_ID_Views: BidirectionalCollection, Collection, Equatable, RandomAccessCollection, Sequence {", "_ViewList_ID"),
        ] {
            c = injectAfterBrace(c, header: hdr, marker: "typealias Index = Swift.Int", insert: "            public typealias Index = Swift.Int\n            public typealias Element = \(elem)\n            public var startIndex: Swift.Int { 0 }\n            public var endIndex: Swift.Int { 0 }\n            public subscript(_ position: Swift.Int) -> \(elem) { fatalError() }")
            c = replaceInType(c, header: hdr, target: "            public var startIndex: Swift.Int { get { fatalError() } }\n", with: "")
            c = replaceInType(c, header: hdr, target: "            public var endIndex: Swift.Int { get { fatalError() } }\n", with: "")
            c = replaceInType(c, header: hdr, target: "    public final var startIndex: Swift.Int { get { fatalError() } }\n", with: "")
            c = replaceInType(c, header: hdr, target: "    public var endIndex: Swift.Int { get { fatalError() } }\n", with: "")
        }

        // DynamicView (AnyView, DebugReplaceableView, IDView)
        for hdr in [
            "public struct AnyView: CustomDebugStringConvertible, DynamicView, PrimitiveView, View {",
            "public struct DebugReplaceableView: DynamicView, PrimitiveView, View {",
            "public struct IDView<A: Hashable, B: View>: DynamicView, View {",
        ] {
            c = replaceInType(c, header: hdr, target: "    public func childInfo(metadata: Any) -> (Any.Type, Any?) { fatalError() }\n", with: "")
            c = replaceInType(c, header: hdr, target: "    public static func makeID() -> Any { fatalError() }\n", with: "")
            c = injectAfterBrace(c, header: hdr, marker: "typealias Metadata = Any", insert: "    public typealias Metadata = Any\n    public func childInfo(metadata: Any) -> (Any.Type, Swift.Int?) { fatalError() }\n    public func makeChildView(metadata: Any, view: AttributeGraph.Attribute<Self>, inputs: _ViewInputs) -> _ViewOutputs { fatalError() }\n    public func makeChildViewList(metadata: Any, view: AttributeGraph.Attribute<Self>, inputs: _ViewListInputs) -> _ViewListOutputs { fatalError() }\n    public static func makeID() -> Swift.Int { 0 }")
        }
        // AnyView / IDView DynamicView.ID
        c = injectAfterBrace(c, header: "public struct AnyView: CustomDebugStringConvertible, DynamicView, PrimitiveView, View {", marker: "typealias ID = Swift.Int", insert: "    public typealias ID = Swift.Int")
        c = injectAfterBrace(c, header: "public struct DebugReplaceableView: DynamicView, PrimitiveView, View {", marker: "typealias ID = Swift.Int", insert: "    public typealias ID = Swift.Int")
        c = replaceInType(c, header: "public struct IDView<A: Hashable, B: View>: DynamicView, View {", target: "    public typealias ID = A\n", with: "    public typealias ID = Swift.Int\n")

        // Small singletons (AddGestureModifier, ArchivedViewInput, TagValueTraitKey, CatalogAppearance,
        // EnvironmentReader, ExplicitTimelineSchedule, FullGestureCallbacks, ResolvableCurrentDate,
        // ResolvableDateInterval, TimeDataFormatting.Resolvable, SizeThatFitsMeasurer, _ValueActionModifier*,
        // _BlurEffect, _OpacityEffect, _RotationEffect)
        c = injectAfterBrace(c, header: "public struct AddGestureModifier<A, B>: GestureViewModifier, MultiViewModifier, PrimitiveViewModifier, ViewModifier {", marker: "typealias ContentGesture = Never", insert: "    public typealias ContentGesture = Never\n    public typealias Combiner = _StubGestureCombiner\n    public var gesture: Never { fatalError() }")
        c = replaceInType(c, header: "public struct AddGestureModifier<A, B>: GestureViewModifier, MultiViewModifier, PrimitiveViewModifier, ViewModifier {", target: "    public var gesture: Any { get { fatalError() } }\n", with: "")
        c = replaceInType(c, header: "public struct ArchivedViewInput: GraphInput, PropertyKey, ViewInput {", target: "    public static var defaultValue: Any { get { fatalError() } }\n", with: "")
        c = replaceInType(c, header: "public struct ArchivedViewInput: GraphInput, PropertyKey, ViewInput {", target: "    public static func valuesEqual(_ arg1: Any, _ arg2: Any) -> Swift.Bool { fatalError() }\n", with: "")
        c = replaceInType(c, header: "public struct ArchivedViewInput: GraphInput, PropertyKey, ViewInput {", target: "    public enum Value:", with: "    public enum _OrigValue:")
        c = replaceInType(c, header: "public struct ArchivedViewInput: GraphInput, PropertyKey, ViewInput {", target: "    public struct Value:", with: "    public struct _OrigValue:")
        c = replaceInType(c, header: "public struct ArchivedViewInput: GraphInput, PropertyKey, ViewInput {", target: "(_ lhs: Value, _ rhs: Value)", with: "(_ lhs: _OrigValue, _ rhs: _OrigValue)")
        c = c.replacingOccurrences(of: "ArchivedViewInput.Value", with: "ArchivedViewInput._OrigValue")
        c = injectAfterBrace(c, header: "public struct ArchivedViewInput: GraphInput, PropertyKey, ViewInput {", marker: "typealias Value = Swift.Int", insert: "    public typealias Value = Swift.Int\n    public static var defaultValue: Swift.Int { 0 }\n    public static func valuesEqual(_ arg1: Swift.Int, _ arg2: Swift.Int) -> Swift.Bool { true }")
        c = replaceInType(c, header: "public struct TagValueTraitKey<A>: _ViewTraitKey {", target: "    public static var defaultValue: Any { get { fatalError() } }\n", with: "")
        c = replaceInType(c, header: "public struct TagValueTraitKey<A>: _ViewTraitKey {", target: "    public enum Value:", with: "    public enum _OrigValue:")
        c = replaceInType(c, header: "public struct TagValueTraitKey<A>: _ViewTraitKey {", target: "(_ lhs: Value, _ rhs: Value)", with: "(_ lhs: _OrigValue, _ rhs: _OrigValue)")
        c = injectAfterBrace(c, header: "public struct TagValueTraitKey<A>: _ViewTraitKey {", marker: "typealias Value = Swift.Int", insert: "    public typealias Value = Swift.Int\n    public static var defaultValue: Swift.Int { 0 }")
        c = replaceInType(c, header: "public struct CatalogAppearance: Hashable, _ResolvedAppearance {", target: "-> Any? where GenericA: AppearanceAssetKey { fatalError() }", with: "-> GenericA.AssetType? where GenericA: AppearanceAssetKey { nil }")
        c = injectAfterBrace(c, header: "public struct CatalogAppearance: Hashable, _ResolvedAppearance {", marker: "func isEqual(to: CatalogAppearance)", insert: "    public func isEqual(to: CatalogAppearance) -> Swift.Bool { fatalError() }")
        c = replaceInType(c, header: "public struct _ResolvedCompositeAppearance: _ResolvedAppearance {", target: "-> Any? where GenericA: AppearanceAssetKey { fatalError() }", with: "-> GenericA.AssetType? where GenericA: AppearanceAssetKey { nil }")
        c = injectAfterBrace(c, header: "public struct _ResolvedCompositeAppearance: _ResolvedAppearance {", marker: "func isEqual(to: _ResolvedCompositeAppearance)", insert: "    public func isEqual(to: _ResolvedCompositeAppearance) -> Swift.Bool { fatalError() }")
        c = injectAfterBrace(c, header: "public struct EnvironmentReader<A>: EnvironmentalView, PrimitiveView, UnaryView, View {", marker: "typealias EnvironmentBody = Never", insert: "    public typealias EnvironmentBody = Never\n    public func body(environment: EnvironmentValues) -> Never { fatalError() }")
        c = injectAfterBrace(c, header: "public struct ExplicitTimelineSchedule<A>: TimelineSchedule {", marker: "typealias Entries = [Date]", insert: "    public typealias Entries = [Date]\n    public func entries(from: Date, mode: TimelineScheduleMode) -> [Date] { [] }")
        c = replaceInType(c, header: "public struct FullGestureCallbacks<A>: GestureCallbacks {", target: "    public static var initialState: Any { get { fatalError() } }\n", with: "")
        c = replaceInType(c, header: "public struct FullGestureCallbacks<A>: GestureCallbacks {", target: "    public func dispatch(phase: GesturePhase<Any>, state: inout Any) -> (() -> ())? { return nil }\n", with: "")
        c = replaceInType(c, header: "public struct FullGestureCallbacks<A>: GestureCallbacks {", target: "    public func cancel(state: FullGestureCallbacks<A>.StateType) -> (() -> ())? { return nil }\n", with: "")
        c = replaceInType(c, header: "public struct FullGestureCallbacks<A>: GestureCallbacks {", target: "    public func dispatch(phase: GesturePhase<A>, state: inout FullGestureCallbacks<A>.StateType) -> (() -> ())? { return nil }\n", with: "")
        c = replaceInType(c, header: "public struct FullGestureCallbacks<A>: GestureCallbacks {", target: "    public func cancel(state: Any) -> (() -> ())? { return nil }\n", with: "")
        c = replaceInType(c, header: "public struct FullGestureCallbacks<A>: GestureCallbacks {", target: "    public enum StateType:", with: "    public enum _OrigStateType:")
        c = replaceInType(c, header: "public struct FullGestureCallbacks<A>: GestureCallbacks {", target: "    public struct StateType:", with: "    public struct _OrigStateType:")
        c = replaceInType(c, header: "public struct FullGestureCallbacks<A>: GestureCallbacks {", target: "state: inout StateType", with: "state: inout _OrigStateType")
        c = replaceInType(c, header: "public struct FullGestureCallbacks<A>: GestureCallbacks {", target: "state: StateType", with: "state: _OrigStateType")
        c = injectAfterBrace(c, header: "public struct FullGestureCallbacks<A>: GestureCallbacks {", marker: "typealias StateType = Swift.Int", insert: "    public typealias Value = A\n    public typealias StateType = Swift.Int\n    public static var initialState: Swift.Int { 0 }\n    public func dispatch(phase: GesturePhase<A>, state: inout Swift.Int) -> (() -> ())? { nil }\n    public func cancel(state: Swift.Int) -> (() -> ())? { nil }")
        for hdr in [
            "public struct ResolvableCurrentDate:",
            "public struct ResolvableDateInterval:",
            "public struct ResolvableProgress:",
            "public struct Resolvable<A, B: Foundation.FormatStyle>: Codable, Hashable, ResolvableStringAttribute, ResolvableStringAttributeRepresentation, TimelineSchedule {",
        ] {
            c = replaceInType(c, header: hdr, target: "    public var schedule: Any? { get { return nil } }\n", with: "")
            c = replaceInType(c, header: hdr, target: "        public var schedule: Any? { get { return nil } }\n", with: "")
            c = replaceInType(c, header: hdr, target: "    public var schedule: (any TimelineSchedule)? { get { return nil } }\n", with: "")
            c = replaceInType(c, header: hdr, target: "        public var schedule: (any TimelineSchedule)? { get { return nil } }\n", with: "")
            c = injectAfterBrace(c, header: hdr, marker: "typealias Schedule = _StubTimelineSchedule", insert: "    public typealias Schedule = _StubTimelineSchedule\n    public typealias Entries = [Date]\n    public var schedule: _StubTimelineSchedule? { nil }\n    public func entries(from: Date, mode: TimelineScheduleMode) -> [Date] { [] }")
        }
        c = injectAfterBrace(c, header: "public struct Resolvable<A, B: Foundation.FormatStyle>: Codable, Hashable, ResolvableStringAttribute, ResolvableStringAttributeRepresentation, TimelineSchedule {", marker: "typealias Family = _StubResolvableFamily", insert: "        public typealias Family = _StubResolvableFamily")
        c = replaceInType(c, header: "public struct SizeThatFitsMeasurer:", target: "    public static var invalidValue: CGSize { get { fatalError() } }\n", with: "")
        c = replaceInType(c, header: "public struct SizeThatFitsMeasurer:", target: "    public static var invalidValue: Any { get { fatalError() } }\n", with: "")
        c = injectAfterBrace(c, header: "public struct SizeThatFitsMeasurer:", marker: "typealias Proposal = Swift.Int", insert: "    public typealias Proposal = Swift.Int\n    public static var invalidValue: CGSize { .zero }\n    public static func measure(proposal: Swift.Int, layoutComputer: LayoutComputer, insets: EdgeInsets) -> CGSize { .zero }\n    public static func measure(given: Swift.Int, in: ViewGraph) -> CGSize { .zero }")
        for hdr in [
            "public struct _ValueActionModifier<A>:",
            "public struct _ValueActionModifier2<A>:",
        ] {
            c = replaceInType(c, header: hdr, target: "    public var value: Any { get { fatalError() } }\n", with: "")
            c = injectAfterBrace(c, header: hdr, marker: "var value: Swift.Int", insert: "    public var value: Swift.Int { 0 }")
        }
        for hdr in [
            "public struct ViewFrame:",
            "public struct _BlurEffect:",
            "public struct _OpacityEffect:",
            "public struct _RotationEffect:",
        ] {
            c = injectAfterBrace(c, header: hdr, marker: "typealias Value = EmptyAnimatableData", insert: "    public typealias Value = EmptyAnimatableData")
        }
        // KeyframeTrack & AnyKeyframes explicit Value/Body (remove conflicting Any/_resolve overloads)
        for hdr in [
            "public struct AnyKeyframes<A>: Keyframes {",
            "public struct AnyKeyframes<A>: Keyframes, PrimitiveKeyframes {",
            "public struct KeyframeTrack<A, B, C>: Keyframes {",
            "public struct KeyframeTrack<A, B, C>: Keyframes, PrimitiveKeyframes {",
        ] {
            c = replaceInType(c, header: hdr, target: "    public func _resolve(into: inout _ResolvedKeyframes<A>, initialValue: A, initialVelocity: A?) -> () {}\n", with: "")
            c = replaceInType(c, header: hdr, target: "    public func _resolve(into: inout _ResolvedKeyframes<Any>, initialValue: Any, initialVelocity: Any?) -> () {}\n", with: "")
            c = injectAfterBrace(c, header: hdr, marker: "func _resolve(into: inout _ResolvedKeyframes<Never>", insert: "    public func _resolve(into: inout _ResolvedKeyframes<Never>, initialValue: Never, initialVelocity: Never?) {}")
        }
        // AttributedTextFormatting.TupleDefinition / ValueConstraint Scope & AttributeKey
        c = injectAfterBrace(c, header: "public struct TupleDefinition<A: AttributeScope, repeat each B>: AttributedTextFormattingDefinition {", marker: "static func _makeDefinition(", insert: "        public static func _makeDefinition(_ arg1: AttributedTextFormatting._Inputs<TupleDefinition<A, repeat each B>>) -> AttributedTextFormatting._Outputs<TupleDefinition<A, repeat each B>> { fatalError() }")
        c = injectAfterBrace(c, header: "public struct ValueConstraint<A: AttributeScope, B: AttributedStringKey>: AttributedTextFormattingDefinition, AttributedTextValueConstraint {", marker: "func constrain(", insert: "        public func constrain(_ arg1: inout AttributedTextFormatting.AttributeContainerProxy<A, B>) {}")

        c = c.replacingOccurrences(
            of: "public static func shouldFinishEarly(in: AnimationSettlingContext<Any>) -> Swift.Bool { fatalError() }",
            with: "public static func shouldFinishEarly(in: AnimationSettlingContext<EmptyAnimatableData>) -> Swift.Bool { fatalError() }")
        c = c.replacingOccurrences(
            of: "    public func convertGlobal(to: CoordinateSpace, transform: ViewTransform) -> () {}\n    public func convert(from: CoordinateSpace, transform: ViewTransform) -> () {}",
            with: "    public func convertGlobal(to: CoordinateSpace, transform: ViewTransform) -> () {}\n    public func convertGlobal(from: CoordinateSpace, transform: ViewTransform) -> () {}\n    public func convert(from: CoordinateSpace, transform: ViewTransform) -> () {}\n    public func convert(to: CoordinateSpace, transform: ViewTransform) -> () {}")
        // Add missing ViewTransformable methods on Path (guarded for idempotency)
        c = injectAfterBrace(c, header: "public struct Path: Equatable, LosslessStringConvertible, Animatable, CustomStringConvertible, InsettableShape, Shape, View, ViewTransformable {", marker: "func convertGlobal(from:", insert: "    public func convertGlobal(from: CoordinateSpace, transform: ViewTransform) {}\n    public func convert(to: CoordinateSpace, transform: ViewTransform) {}")
        // 6. Deduplicate non-throwing `encode(to: inout ProtobufEncoder)` when a throwing overload exists in the same type.
        c = deduplicateProtobufEncode(c)

        // 7. Missing private C / AttributeGraph / Observation / AttributedString types (idempotent).
        if !c.contains("public struct AGAttribute:") {
            c += """

            public struct AGAttribute: Hashable, Sendable {}
            public struct AGWeakAttribute: Hashable, Sendable {}
            public struct AGSubgraphRef: Hashable, Sendable {}
            public struct AGGraphRef: Hashable, Sendable {}
            public struct AGTupleType: Hashable, Sendable {}
            public struct CGSVGDocumentRef: Hashable, Sendable {}
            public struct SPSize3D: Hashable, Sendable {}
            public struct NSUnderlineStyle: OptionSet, Hashable, Sendable {
                public let rawValue: Swift.Int
                public init(rawValue: Swift.Int) { self.rawValue = rawValue }
            }
            public struct NSTextLayoutManager: Hashable, Sendable {}
            public struct NSParagraphStyle: Hashable, Sendable {}
            public struct NSTextAttachment: Hashable, Sendable {}
            public struct NSTextLineFragment: Hashable, Sendable {}
            """
        }
        if !c.contains("struct AttributeDependencies") {
            c += """

            extension Foundation.AttributedString {
                public struct AttributeDependencies: Hashable, Sendable {}
            }
            extension Foundation.NSAttributedString {
                public struct Metrics: Hashable, Sendable {}
            }
            """
        }
        if !c.contains("struct _AccessList") {
            c += """

            extension Observation.ObservationTracking {
                public struct _AccessList: Hashable, Sendable {}
            }
            """
        }

        // 8. Default protocol extensions & `Never` conformances (idempotent).
        if !c.contains("public struct _StubViewInput: ViewInput") {
            c += """

            public struct _StubResolvableFamily: ResolvableStringAttributeFamily {
                public static var attribute: NSAttributedString.Key { fatalError() }
                public static func decode(from: Swift.Decoder) throws -> (any ResolvableStringAttribute)? { nil }
            }
            public struct _StubAccessibilityPlatformSafe: AccessibilityPlatformSafe, Equatable {}
            public struct _StubAlignmentGuide: AlignmentGuide {
                public var key: AlignmentKey { fatalError() }
            }
            public struct _StubViewTransformable: ViewTransformable {
                public func convertGlobal(to: CoordinateSpace, transform: ViewTransform) {}
                public func convertGlobal(from: CoordinateSpace, transform: ViewTransform) {}
                public func convert(from: CoordinateSpace, transform: ViewTransform) {}
                public func convert(to: CoordinateSpace, transform: ViewTransform) {}
            }
            public struct _StubGestureCombiner: GestureCombiner {
                public typealias Result = Never
                public static var exclusionPolicy: GestureResponderExclusionPolicy { fatalError() }
                public static func combine(_ arg1: AnyGesture<()>, _ arg2: AnyGesture<()>) -> Never { fatalError() }
            }
            public struct _StubTimelineSchedule: TimelineSchedule {
                public typealias Entries = [Date]
                public func entries(from: Date, mode: TimelineScheduleMode) -> [Date] { [] }
            }
            public struct _StubHVStack: HVStack {
                public typealias MinorAxisAlignment = _StubAlignmentGuide
                public var alignment: _StubAlignmentGuide { fatalError() }
                public static var majorAxis: Axis { fatalError() }
                public static var resizeChildrenWithTrailingOverflow: Swift.Bool { false }
                public static var _viewListOptions: Swift.Int { 0 }
                public var spacing: CGFloat? { nil }
            }
            public struct _StubViewInput: ViewInput {
                public typealias Value = Swift.Int
                public static var defaultValue: Swift.Int { 0 }
                public static var keyDescription: Swift.String { "" }
                public static func valuesEqual(_ arg1: Swift.Int, _ arg2: Swift.Int) -> Swift.Bool { true }
            }
            public struct _StubCodingProxy: Codable, Hashable, Sendable {}

            extension Never: View, ViewModifier, Gesture, CustomHoverEffect, InternalCustomHoverEffect, ShapeStyle, Animatable, Shape, InsettableShape, Layout, KeyframeTrackContent, AttributedTextFormattingDefinition, Keyframes {
                public typealias Body = Never
                public typealias Value = Never
                public typealias Resolved = Never
                public typealias AnimatableData = EmptyAnimatableData
                public typealias InsetShape = Never
                public typealias WrappedEffectType = Never
                public typealias Cache = ()
                public typealias Scope = AttributeScopes.FoundationAttributes
                public var body: Never { fatalError() }
                public var animatableData: EmptyAnimatableData { get { fatalError() } set {} }
                public var systemHoverEffect: SystemHoverEffect { fatalError() }
                public var wrappedEffect: Never { fatalError() }
                public var layoutDirectionBehavior: LayoutDirectionBehavior { fatalError() }
                public static var role: ShapeRole { fatalError() }
                public static var layoutProperties: LayoutProperties { fatalError() }
                public func sizeThatFits(_ arg1: ProposedViewSize) -> CGSize { fatalError() }
                public func path(in: CGRect) -> Path { fatalError() }
                public func inset(by: CGFloat) -> Never { fatalError() }
                public func _apply(to: inout _ShapeStyle_Shape) {}
                public static func _apply(to: inout _ShapeStyle_ShapeType) {}
                public func resolve(in: EnvironmentValues) -> Never { fatalError() }
                public static func _makeView(view: _GraphValue<Never>, inputs: _ViewInputs) -> _ViewOutputs { fatalError() }
                public static func _makeViewList(view: _GraphValue<Never>, inputs: _ViewListInputs) -> _ViewListOutputs { fatalError() }
                public static func _viewListCount(inputs: _ViewListCountInputs) -> Swift.Int? { nil }
                public static func _makeView(modifier: _GraphValue<Never>, inputs: _ViewInputs, body: @escaping (_Graph, _ViewInputs) -> _ViewOutputs) -> _ViewOutputs { fatalError() }
                public static func _makeViewList(modifier: _GraphValue<Never>, inputs: _ViewListInputs, body: @escaping (_Graph, _ViewListInputs) -> _ViewListOutputs) -> _ViewListOutputs { fatalError() }
                public static func _viewListCount(inputs: _ViewListCountInputs, body: (_ViewListCountInputs) -> Swift.Int?) -> Swift.Int? { nil }
                public static func _makeView<GenericA>(view: _GraphValue<_ShapeView<GenericA, Never>>, inputs: _ViewInputs) -> _ViewOutputs where GenericA: Shape { fatalError() }
                public static func _makeGesture(gesture: _GraphValue<Never>, inputs: _GestureInputs) -> _GestureOutputs<Never> { fatalError() }
                public static func _makeCustomHoverEffect(effect: _GraphValue<Never>, inputs: _CustomHoverEffectInputs, body: @escaping (_CustomHoverEffectInputs) -> _CustomHoverEffectOutputs) -> _CustomHoverEffectOutputs { fatalError() }
                public static func _makeAnimatable(value: inout _GraphValue<Never>, inputs: _GraphInputs) {}
                public func body(content: EmptyHoverEffect) -> Never { fatalError() }
                public func body(content: _ViewModifier_Content<Never>) -> Never { fatalError() }
                public func makeCache(subviews: LayoutSubviews) -> () { () }
                public func updateCache(_ arg1: inout (), subviews: LayoutSubviews) {}
                public func explicitAlignment(of: HorizontalAlignment, in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGFloat? { nil }
                public func explicitAlignment(of: VerticalAlignment, in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGFloat? { nil }
                public func spacing(subviews: LayoutSubviews, cache: inout ()) -> ViewSpacing { fatalError() }
                public func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize { fatalError() }
                public func placeSubviews(in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {}
                public static func _makeLayoutView(root: _GraphValue<Never>, inputs: _ViewInputs, body: (_Graph, _ViewInputs) -> _ViewListOutputs) -> _ViewOutputs { fatalError() }
                public func _resolve(into: inout _ResolvedKeyframeTrackContent<Never>) {}
                public func _resolve(into: inout _ResolvedKeyframes<Never>, initialValue: Never, initialVelocity: Never?) {}
                public static func _makeDefinition(_ arg1: AttributedTextFormatting._Inputs<Never>) -> AttributedTextFormatting._Outputs<Never> { fatalError() }
            }

            extension View {
                public typealias Body = Never
                public var body: Never { fatalError() }
                public static func _makeView(view: _GraphValue<Self>, inputs: _ViewInputs) -> _ViewOutputs { fatalError() }
                public static func _makeViewList(view: _GraphValue<Self>, inputs: _ViewListInputs) -> _ViewListOutputs { fatalError() }
                public static func _viewListCount(inputs: _ViewListCountInputs) -> Swift.Int? { nil }
            }
            extension ViewModifier {
                public typealias Body = Never
                public func body(content: _ViewModifier_Content<Self>) -> Never { fatalError() }
                public static func _makeView(modifier: _GraphValue<Self>, inputs: _ViewInputs, body: @escaping (_Graph, _ViewInputs) -> _ViewOutputs) -> _ViewOutputs { fatalError() }
                public static func _makeViewList(modifier: _GraphValue<Self>, inputs: _ViewListInputs, body: @escaping (_Graph, _ViewListInputs) -> _ViewListOutputs) -> _ViewListOutputs { fatalError() }
                public static func _viewListCount(inputs: _ViewListCountInputs, body: (_ViewListCountInputs) -> Swift.Int?) -> Swift.Int? { nil }
            }
            extension Animatable {
                public typealias AnimatableData = EmptyAnimatableData
                public var animatableData: EmptyAnimatableData { get { fatalError() } set {} }
                public static func _makeAnimatable(value: inout _GraphValue<Self>, inputs: _GraphInputs) {}
            }
            extension Transition {
                public typealias Body = Never
                public static var properties: TransitionProperties { fatalError() }
                public func _makeContentTransition(transition: inout _Transition_ContentTransition) {}
                public func body(content: PlaceholderContentView<Self>, phase: TransitionPhase) -> Never { fatalError() }
            }
            extension Layout {
                public typealias Cache = ()
                public static var layoutProperties: LayoutProperties { fatalError() }
                public func makeCache(subviews: LayoutSubviews) -> () { () }
                public func updateCache(_ arg1: inout Self.Cache, subviews: LayoutSubviews) {}
                public func explicitAlignment(of: HorizontalAlignment, in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Self.Cache) -> CGFloat? { nil }
                public func explicitAlignment(of: VerticalAlignment, in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Self.Cache) -> CGFloat? { nil }
                public func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Self.Cache) -> CGSize { fatalError() }
                public func spacing(subviews: LayoutSubviews, cache: inout Self.Cache) -> ViewSpacing { fatalError() }
                public func placeSubviews(in: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout Self.Cache) {}
                public static func _makeLayoutView(root: _GraphValue<Self>, inputs: _ViewInputs, body: (_Graph, _ViewInputs) -> _ViewListOutputs) -> _ViewOutputs { fatalError() }
            }
            extension Shape {
                public var layoutDirectionBehavior: LayoutDirectionBehavior { fatalError() }
                public static var role: ShapeRole { fatalError() }
                public func sizeThatFits(_ arg1: ProposedViewSize) -> CGSize { fatalError() }
            }
            extension ViewInputPredicate {
                public static func evaluate(inputs: _GraphInputs) -> Swift.Bool { fatalError() }
                public static func evaluate(listInputs: _ViewListInputs) -> Swift.Bool { fatalError() }
            }
            extension ViewInputFlag {
                public typealias Input = _StubViewInput
                public static var value: Any { fatalError() }
            }
            extension ShapeStyle {
                public typealias Resolved = Never
                public func _apply(to: inout _ShapeStyle_Shape) {}
                public static func _apply(to: inout _ShapeStyle_ShapeType) {}
                public static func _makeView<GenericA>(view: _GraphValue<_ShapeView<GenericA, Self>>, inputs: _ViewInputs) -> _ViewOutputs where GenericA: Shape { fatalError() }
                public func resolve(in: EnvironmentValues) -> Never { fatalError() }
            }
            extension CodableByProxy {
                public typealias CodingProxy = _StubCodingProxy
                public static func unwrap(codingProxy: _StubCodingProxy) -> Self { fatalError() }
                public var codingProxy: _StubCodingProxy { fatalError() }
            }
            extension AccessibilityOptionalPropertyKey {
                public typealias NonOptionalPropertyValue = Swift.Int
                public static var valueType: Any { fatalError() }
            }
            extension Gesture {
                public typealias Body = Never
                public typealias Value = Never
                public var body: Never { fatalError() }
                public static func _makeGesture(gesture: _GraphValue<Self>, inputs: _GestureInputs) -> _GestureOutputs<Self.Value> { fatalError() }
            }
            extension CustomHoverEffect {
                public typealias Body = Never
                public func body(content: EmptyHoverEffect) -> Never { fatalError() }
                public static func _makeCustomHoverEffect(effect: _GraphValue<Self>, inputs: _CustomHoverEffectInputs, body: @escaping (_CustomHoverEffectInputs) -> _CustomHoverEffectOutputs) -> _CustomHoverEffectOutputs { fatalError() }
            }
            extension InternalCustomHoverEffect {
                public typealias WrappedEffectType = Never
                public var systemHoverEffect: SystemHoverEffect { fatalError() }
                public var wrappedEffect: Never { fatalError() }
            }
            extension InsettableShape {
                public typealias InsetShape = Self
                public func inset(by: CGFloat) -> Self { fatalError() }
            }
            extension ContentResponder {
                public func contentPath(size: CGSize, kind: ContentShapeKinds) -> Path { fatalError() }
                public func contains(points: UnsafeBufferPointer<CGPoint>, size: CGSize) -> BitVector64 { fatalError() }
                public func contentPath(size: CGSize) -> Path { fatalError() }
            }
            extension KeyframeTrackContent {
                public typealias Value = Never
                public typealias Body = Never
                public var body: Never { fatalError() }
                public func _resolve(into: inout _ResolvedKeyframeTrackContent<Never>) {}
            }
            extension _VariadicView_ViewRoot {
                public typealias Body = Never
                public func body(children: _VariadicView_Children) -> Never { fatalError() }
                public static func _viewListCount(inputs: _ViewListCountInputs, body: (_ViewListCountInputs) -> Swift.Int?) -> Swift.Int? { nil }
                public static func _makeView(root: _GraphValue<Self>, inputs: _ViewInputs, body: (_Graph, _ViewInputs) -> _ViewListOutputs) -> _ViewOutputs { fatalError() }
                public static func _makeViewList(root: _GraphValue<Self>, inputs: _ViewListInputs, body: @escaping (_Graph, _ViewListInputs) -> _ViewListOutputs) -> _ViewListOutputs { fatalError() }
            }
            extension PropertyKey {
                public static var keyDescription: Swift.String { "" }
                public static func valuesEqual(_ arg1: Self.Value, _ arg2: Self.Value) -> Swift.Bool { fatalError() }
            }
            extension RoundedRectangularShape {
                public var corners: CornerMaskingConfiguration? { nil }
                public func corners(in: CGSize?) -> RoundedRectangularShapeCorners? { nil }
            }
            extension CornerConfigurationShape_v1 {
                public static var defaultCornerConfiguration: Any { fatalError() }
            }
            extension AttributedTextFormattingDefinition {
                public typealias Body = Never
                public var body: Never { fatalError() }
                public static func _makeDefinition(_ arg1: AttributedTextFormatting._Inputs<Self>) -> AttributedTextFormatting._Outputs<Self> { fatalError() }
            }
            extension Keyframes {
                public typealias Body = Never
                public var body: Never { fatalError() }
                public func _resolve(into: inout _ResolvedKeyframes<Self.Value>, initialValue: Self.Value, initialVelocity: Self.Value?) {}
            }
            extension ViewGraphRootValueUpdater {
                public func setNeedsUpdate() {}
                public func didUpdate(gestureCategory: GestureCategory, in: EventBindingManager) {}
                public func updateEnvironment() {}
                public func updateFocusedItem() {}
                public func updateSafeArea() {}
                public func updateTransform() {}
                public func updateSize() {}
                public func updateAccessibilityEnvironment() {}
                public func updateRootView() {}
                public func updateFocusedValues() {}
                public func updateFocusStore() {}
                public func updateContainerSize() {}
            }
            extension ViewGraphDelegate {
                public func updateGraph<GenericA>(body: (GraphHost) -> GenericA) -> GenericA { fatalError() }
                public func graphDidChange() {}
                public func requestUpdate(after: Swift.Double) {}
                public func `as`<GenericA>(_ arg1: GenericA.Type) -> GenericA? { nil }
            }
            extension EventBindingManagerDelegate {
                public func didUpdate(phase: GesturePhase<()>, in: EventBindingManager) {}
                public func requestHoverUpdate(in: EventBindingManager) {}
                public func didBind(to: EventBinding, id: EventID) {}
            }
            extension AnyGestureResponder {
                public func makeSubviewsGesture(inputs: _GestureInputs) -> _GestureOutputs<()> { fatalError() }
            }
            extension Location {
                public func update() -> (Self.Value, Swift.Bool) { fatalError() }
            }
            extension InterpolatableContent {
                public func defaultAnimation(to: Self) -> Animation? { nil }
            }
            extension DerivedLayout {
                public typealias Base = Never
                public var base: Never { fatalError() }
            }
            extension LazyHVStack {
                public typealias Base = _StubHVStack
                public var base: _StubHVStack { fatalError() }
            }
            extension LazyLayout {
                public typealias Cache = ()
                public static var initialCache: () { () }
                public static var layoutProperties: _LazyLayout_Properties { fatalError() }
                public var pinnedViews: PinnedScrollableViews { fatalError() }
                public func firstIndex<GenericA>(of: GenericA, subviews: _LazyLayout_Subviews, context: _LazyLayout_PlacementContext) -> Swift.Int? where GenericA: Hashable { nil }
                public func spacing(subviews: _LazyLayout_Subviews, context: _LazyLayout_SizeAndSpacingContext, cache: ()) -> Spacing { fatalError() }
                public func place(subviews: _LazyLayout_Subviews, context: _LazyLayout_PlacementContext, cache: inout (), in: inout _LazyLayout_Placements) {}
                public func estimatedPlacement(subviews: _LazyLayout_Subviews, context: _LazyLayout_EstimatedPlacementContext, cache: (), in: inout _LazyLayout_EstimatedPlacements) {}
                public func proposeSizes(at: Swift.Int, subviews: _LazyLayout_Subviews, context: _LazyLayout_PlacementContext, cache: (), in: inout _LazyLayout_ProposedSizes) {}
                public func boundingRect(at: Swift.Int, subviews: _LazyLayout_Subviews, context: _LazyLayout_PlacementContext, cache: ()) -> CGRect? { nil }
                public func finalPlacement(oldIndex: Swift.Int, oldPlacedSubviews: [_LazyLayout_PlacedSubview], newPlacedSubviews: [_LazyLayout_PlacedSubview], wasRemovedFromSubviews: Swift.Bool, context: _LazyLayout_PlacementContext, subviews: _LazyLayout_Subviews, cache: ()) -> _Placement { fatalError() }
                public func initialPlacement(newIndex: Swift.Int, newPlacedSubviews: [_LazyLayout_PlacedSubview], oldPlacedSubviews: [_LazyLayout_PlacedSubview], wasInsertedToSubviews: Swift.Bool, context: _LazyLayout_PlacementContext, subviews: _LazyLayout_Subviews, cache: ()) -> _Placement { fatalError() }
                public func sizeThatFits(proposedSize: ProposedViewSize, subviews: _LazyLayout_Subviews, context: _LazyLayout_SizeAndSpacingContext, cache: ()) -> CGSize { .zero }
            }
            extension LazyStack {
                public typealias MinorGeometry = Swift.Int
                public var headerAnchor: UnitPoint { fatalError() }
                public var footerAnchor: UnitPoint { fatalError() }
                public static var majorAxis: Axis { fatalError() }
                public var spacing: CGFloat? { nil }
                public func flexibleMinorSize(subviews: _LazyLayout_Subviews) -> CGFloat { 0 }
                public func lengthAndSpacing(subviews: [_LazyLayout_Subview], predecessors: [_LazyLayout_Subview]?, minorGeometry: Swift.Int) -> (length: CGFloat, spacing: CGFloat) { (0, 0) }
                public func minorGeometry(updatingSize: inout CGFloat) -> (count: Swift.Int, data: Swift.Int) { (0, 0) }
                public func place(subviews: [_LazyLayout_Subview], length: CGFloat?, minorGeometry: Swift.Int, emit: (_LazyLayout_Subview, CGPoint, _ProposedSize, UnitPoint) -> ()) {}
            }
            extension HVStack {
                public typealias MinorAxisAlignment = _StubAlignmentGuide
                public var alignment: _StubAlignmentGuide { fatalError() }
                public static var majorAxis: Axis { fatalError() }
                public static var resizeChildrenWithTrailingOverflow: Swift.Bool { false }
                public var spacing: CGFloat? { nil }
            }
            extension ValueActionModifierProtocol {
                public typealias Value = Swift.Int
            }
            extension AnimationFinishingDefinition {
                public typealias Value = EmptyAnimatableData
            }
            extension ViewGraphGeometryMeasurer {
                public typealias Size = CGSize
            }
            extension AnchorProtocol {
                public typealias AnchorValue = _StubViewTransformable
                public typealias OutputValue = Swift.Int
                public static func hashValue(_ arg1: _StubViewTransformable, into: inout Hasher) {}
                public func prepare(geometry: AnchorGeometry) -> _StubViewTransformable { fatalError() }
                public static func valueIsEqual(lhs: _StubViewTransformable, rhs: _StubViewTransformable) -> Swift.Bool { true }
                public static func outputValue(anchorValue: _StubViewTransformable) -> Swift.Int { 0 }
                public static var defaultAnchor: _StubViewTransformable { fatalError() }
            }
            extension AnyCodableBox {
                public typealias Tag = Color.ProviderTag
            }
            extension CodableBoxTag {
                public typealias Box = AnyColorBox
            }
            extension ResolvableStringAttributeRepresentation {
                public typealias Family = Never
            }
            """
        }
        if c.contains("protocol PropertyKeyLookup") && !c.contains("extension PropertyKeyLookup") {
            c += """

            public struct _StubPropertyKey: PropertyKey {
                public typealias Value = Swift.Int
                public static var defaultValue: Swift.Int { 0 }
                public static var keyDescription: Swift.String { "" }
                public static func valuesEqual(_ arg1: Swift.Int, _ arg2: Swift.Int) -> Swift.Bool { true }
            }
            extension PropertyKeyLookup {
                public typealias Primary = _StubPropertyKey
                public typealias Secondary = _StubPropertyKey
            }
            """
        }
        if c.contains("protocol LayoutEngine") && !c.contains("extension LayoutEngine") {
            c += """

            extension LayoutEngine {
                public func childPlacement(at: ViewSize, placementContext: _PositionAwarePlacementContext) -> _Placement { fatalError() }
            }
            """
        }
        if c.contains("protocol ConditionallyArchivableView") && !c.contains("extension ConditionallyArchivableView") {
            c += """

            extension ConditionallyArchivableView {
                public typealias ArchivedBody = Never
                public var archivedBody: Never { fatalError() }
            }
            """
        }

        // Avoid @_opaqueReturnTypeOf("$s7SwiftUI...") in SwiftUICore.swiftinterface for
        // @_originallyDefinedIn(module: "SwiftUI") ArrangementViewStyle structs (fails
        // verify-emitted-module-interface with unable to resolve type for _opaqueReturnTypeOf).
        c = c.replacingOccurrences(
            of: "    public func makeBody(configuration: ArrangementViewStyleConfiguration) -> Any { fatalError() }\n",
            with: "")
        c = c.replacingOccurrences(
            of: "    public func makeBody(configuration: ArrangedViewsStyleConfiguration_v0) -> Any { fatalError() }\n",
            with: "")
        c = c.replacingOccurrences(
            of: "    public func makeBody(configuration: ArrangementViewStyleConfiguration) -> some View { fatalError() }",
            with: "    public func makeBody(configuration: ArrangementViewStyleConfiguration) -> EmptyView { fatalError() }")
        c = c.replacingOccurrences(
            of: "    public func makeBody(configuration: ArrangedViewsStyleConfiguration_v0) -> some View { fatalError() }",
            with: "    public func makeBody(configuration: ArrangedViewsStyleConfiguration_v0) -> EmptyView { fatalError() }")

        if let dupRepRegex = try? NSRegularExpression(
            pattern: #"(?m)^[ \t]*public static func representation<GenericA>[^\n]*where GenericA: TimeDataSourceStorage,\s+GenericA\.Value == Date[^\n]*\n"#,
            options: []
        ) {
            c = dupRepRegex.stringByReplacingMatches(in: c, options: [], range: NSRange(location: 0, length: (c as NSString).length), withTemplate: "")
        }
        if let stripFmtInputRegex = try? NSRegularExpression(
            pattern: #"(where GenericA: TimeDataSourceStorage),\s+[A-Za-z0-9_]+\.FormatInput == GenericA\.Value"#,
            options: []
        ) {
            c = stripFmtInputRegex.stringByReplacingMatches(in: c, options: [], range: NSRange(location: 0, length: (c as NSString).length), withTemplate: "$1")
        }

        return c
    }

    private static func matchingCloseBrace(in code: String, afterOpenBrace start: String.Index) -> String.Index {
        var depth = 1
        var idx = start
        while idx < code.endIndex {
            let ch = code[idx]
            if ch == "{" { depth += 1 }
            else if ch == "}" {
                depth -= 1
                if depth == 0 { return idx }
            }
            idx = code.index(after: idx)
        }
        return code.endIndex
    }

    private static func injectAfterBrace(_ code: String, header: String, marker: String, insert: String) -> String {
        var out = code
        var searchStart = out.startIndex
        while let r = out.range(of: header, range: searchStart..<out.endIndex) {
            guard let braceIdx = out[r.lowerBound...].firstIndex(of: "{") else { break }
            let afterBrace = out.index(after: braceIdx)
            let end = matchingCloseBrace(in: out, afterOpenBrace: afterBrace)
            if !out[afterBrace..<end].contains(marker) {
                let insertion = "\n" + insert
                out.insert(contentsOf: insertion, at: afterBrace)
                searchStart = out.index(afterBrace, offsetBy: insertion.count)
            } else {
                searchStart = afterBrace
            }
        }
        return out
    }

    private static func replaceInType(_ code: String, header: String, target: String, with replacement: String) -> String {
        var out = code
        var searchStart = out.startIndex
        while let r = out.range(of: header, range: searchStart..<out.endIndex) {
            guard let braceIdx = out[r.lowerBound...].firstIndex(of: "{") else { break }
            let afterBrace = out.index(after: braceIdx)
            let end = matchingCloseBrace(in: out, afterOpenBrace: afterBrace)
            let bodyRange = afterBrace..<end
            let body = String(out[bodyRange])
            if body.contains(target) {
                let replaced = body.replacingOccurrences(of: target, with: replacement)
                out.replaceSubrange(bodyRange, with: replaced)
                searchStart = out.index(afterBrace, offsetBy: replaced.count)
            } else {
                searchStart = afterBrace
            }
        }
        return out
    }

    private static func deduplicateProtobufEncode(_ code: String) -> String {
        let nonThrow = "    public func encode(to: inout ProtobufEncoder) -> () {}"
        let throwing = "    public func encode(to: inout ProtobufEncoder) throws -> () {}"
        let lines = code.components(separatedBy: "\n")
        var out: [String] = []
        out.reserveCapacity(lines.count)
        var block: [String] = []
        var braceDepth = 0

        func flushBlock() {
            let hasThrow = block.contains { $0 == throwing }
            if hasThrow {
                out.append(contentsOf: block.filter { $0 != nonThrow })
            } else {
                out.append(contentsOf: block)
            }
            block.removeAll(keepingCapacity: true)
        }

        for line in lines {
            block.append(line)
            for ch in line {
                if ch == "{" { braceDepth += 1 }
                else if ch == "}" { braceDepth -= 1 }
            }
            if braceDepth <= 0 {
                braceDepth = 0
                flushBlock()
            }
        }
        flushBlock()
        return out.joined(separator: "\n")
    }
}
