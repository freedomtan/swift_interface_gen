import Foundation

extension SwiftInterfaceGen {
    static func postProcessSwiftUI(_ code: String, parser: Parser) -> String {
        var c = code

        // 1. ObjC -> Swift renames.
        let renames: [(String, String)] = [
            ("AXCustomContentImportance", "AXCustomContent.Importance"),
            ("NSAccessibilitySubrole", "NSAccessibility.Subrole"),
            ("NSAccessibilityRole", "NSAccessibility.Role"),
            ("NSFormatter", "Formatter"),
        ]
        for (old, new) in renames {
            c = c.replaceWord(old, with: new, allowPrecededByDot: false)
        }

        // 2. Empty SwiftUICore-moved protocols that need associatedtype Value = Any.
        for proto in ["Gesture", "PreferenceKey", "HostPreferenceKey", "_ViewTraitKey", "EnvironmentKey"] {
            c = c.replacingOccurrences(
                of: "public protocol \(proto) {\n}",
                with: "public protocol \(proto) {\n    associatedtype Value = Any\n}")
        }

        // 3. Undeclared internal protocols from SwiftUICore referenced in conformance lists.
        let internalProtocols = [
            "PrimitiveView", "ViewAlias", "PrimitiveViewModifier", "MultiViewModifier",
            "UnaryView", "PrimitiveGesture", "DynamicProperty", "PubliclyPrimitiveGesture",
            "PrimitiveShapeStyle", "GraphDelegate", "ViewGraphDelegate", "ViewGraphOwner",
            "ViewGraphRootValueUpdater", "ViewRendererHost", "MultiView", "PubliclyEncodable",
            "ProtobufDecodableMessage", "ProtobufEncodableMessage", "InsettableShape",
            "ConditionallyArchivableView", "Feature", "GraphInput", "PropertyKey",
            "ViewInput", "ViewInputBoolFlag", "ViewInputFlag", "UserDefaultKeyedFeature", "CodableByProtobuf",
            "ViewGraphFeature", "EventBindingManagerDelegate", "EventGraphHost",
            "PlatformHitTestingEventProvider", "RootContainerShapeProvider",
            "RootGestureRecognizerContainerProviding", "RootTransformProvider",
            "SceneRegionFeatureHost", "SceneStorageHost", "ViewGraphRenderDelegate",
            "ViewGraphRenderObserver", "RemovableAttribute", "DataDetectorLineStyleResolver",
            "ProtobufEnum", "DataDetectorTextResolutionFactory", "TextRepresentableProvider",
            "Transition", "UnaryViewModifier", "UnaryLayout", "ContentResponder",
            "RendererLeafView", "DerivedLayout", "GeometryEffect", "Location",
        ]
        for proto in internalProtocols {
            let escaped = NSRegularExpression.escapedPattern(for: proto)
            if c.containsWord(proto) &&
               c.range(of: "\\b(?:protocol|struct|class|enum|typealias)\\s+\(escaped)\\b", options: .regularExpression) == nil {
                c += "\npublic protocol \(proto) {}\n"
            }
        }

        // 4. Undeclared SwiftUICore value/class types.
        let internalStructs = [
            "ViewRenderingPhase", "Time", "ViewGraphRootValues", "SafeAreaRegions",
            "ResponderNode", "AGAttribute", "AnyShapeStyle", "LayoutDirectionBehavior",
            "OptionalEdgeInsets", "AttributeCountTestInfo", "UpdateGroup",
            "PlatformHitTestingManager", "TouchType", "Chirality", "DynamicTypeSize",
            "TransitionProperties", "ColorRenderingMode", "SymbolRenderingMode",
            "LayoutProperties",
        ]
        for s in internalStructs {
            let escaped = NSRegularExpression.escapedPattern(for: s)
            if c.containsWord(s) &&
               c.range(of: "\\b(?:protocol|struct|class|enum|typealias)\\s+\(escaped)\\b", options: .regularExpression) == nil {
                c += "\npublic struct \(s): Hashable, Sendable {}\n"
            }
        }
        for gs in ["TupleView", "AnyGesture", "AnyLocation"] {
            let escaped = NSRegularExpression.escapedPattern(for: gs)
            if c.containsWord(gs) &&
               c.range(of: "\\b(?:protocol|struct|class|enum|typealias)\\s+\(escaped)\\b", options: .regularExpression) == nil {
                c += "\npublic struct \(gs)<A> {}\n"
            }
        }
        if c.containsWord("ObservedObject") &&
           c.range(of: "\\bstruct\\s+ObservedObject\\b", options: .regularExpression) == nil {
            c += "\npublic struct ObservedObject<A> {\n    public struct Wrapper {}\n}\n"
        }
        if c.containsWord("ViewGraphHost") &&
           c.range(of: "\\bstruct\\s+ViewGraphHost\\b", options: .regularExpression) == nil {
            c += "\npublic struct ViewGraphHost {\n    public struct GeometryObservationReasons: Hashable, Sendable {}\n}\n"
        }
        if c.containsWord("AnyArchivedViewHost") &&
           c.range(of: "\\bclass\\s+AnyArchivedViewHost\\b", options: .regularExpression) == nil {
            c += "\nopen class AnyArchivedViewHost {}\n"
        }
        for proto in ["Location", "Transition"] {
            if !c.contains("\npublic protocol \(proto) {") {
                c += "\npublic protocol \(proto) {}\n"
            }
        }
        if !c.contains("\npublic struct _VariadicView:") {
            c += "\npublic struct _VariadicView: Hashable, Sendable {}\n"
        }
        if c.containsWord("EmptyScene") &&
           c.range(of: "\\bstruct\\s+EmptyScene\\b", options: .regularExpression) == nil {
            c += """

            public struct EmptyScene: Scene {
                public var body: Never { fatalError() }
                public static func _makeScene(scene: _GraphValue<EmptyScene>, inputs: _SceneInputs) -> _SceneOutputs { fatalError() }
            }
            """
        }

        // Nested types on SwiftUICore types.
        if !c.contains("extension _VariadicView {\n    public struct Tree") {
            c += "\nextension _VariadicView {\n    public struct Tree<A, B> {}\n}\n"
        }
        if !c.contains("extension DisplayList {\n    public struct ViewRenderer") {
            c += "\nextension DisplayList {\n    public struct ViewRenderer {}\n}\n"
        }
        if !c.contains("extension Color {\n    public struct ResolvedHDR") {
            c += "\nextension Color {\n    public struct ResolvedHDR {}\n}\n"
        }
        if !c.contains("extension CoreGlue2 {\n    public struct CodableAttachmentCellTypeResult") {
            c += "\nextension CoreGlue2 {\n    public struct CodableAttachmentCellTypeResult {}\n}\n"
        }
        if !c.contains("extension Text {\n    public struct Scale") {
            c += "\nextension Text {\n    public struct Scale {}\n    public struct Baseline {}\n}\n"
        }
        if !c.contains("protocol _SwiftUI_AngleComparable") {
            c += """

            public protocol _SwiftUI_AngleComparable: Comparable {}
            extension _SwiftUI_AngleComparable {
                public static func ==(_ lhs: Self, _ rhs: Self) -> Bool { fatalError() }
                public static func <(_ lhs: Self, _ rhs: Self) -> Bool { fatalError() }
            }
            extension Angle: _SwiftUI_AngleComparable {}
            """
        }
        let swiftUICorePlaceholderEnums = [
            "AccessibilityAdjustmentDirection", "AccessibilityHeadingLevel",
            "AttributedTextFormatting", "Axis", "ColorScheme", "ControlSize",
            "CoordinateSpace", "Edge", "HorizontalDirection", "HorizontalEdge",
            "RoundedCornerStyle", "ScrollPhase", "TextAlignment",
            "TimelineScheduleMode", "TransitionPhase", "VerticalDirection",
            "VerticalEdge", "Visibility", "WorldRecenterPhase", "_VAlignment",
            "_ViewDebug",
        ]
        for enumName in swiftUICorePlaceholderEnums {
            c = c.replacingOccurrences(
                of: "public enum \(enumName) {\n    case _mock\n",
                with: "public enum \(enumName) {\n    case _mock(Never)\n")
        }
        c = c.replacingOccurrences(
            of: "public var textScale: Text.Scale?",
            with: "public var textScale: SwiftUI.Text.Scale?")

        // 5. Base View / ViewModifier conformances + Never conformances & default witnesses.
        if !c.contains("extension EmptyView: View {}") {
            c += """

            extension EmptyView: View {}
            extension AnyView: View {}
            extension EmptyModifier: ViewModifier {}
            public struct _DefaultIdentifiable: Identifiable {
                public var id: Swift.Int { 0 }
            }
            public struct _DefaultButtonStyle: ButtonStyle {
                public func makeBody(configuration: ButtonStyleConfiguration) -> EmptyView { fatalError() }
            }
            extension Never: View, ViewModifier, PickerContent, TabContent {
                public typealias TableRowValue = _DefaultIdentifiable
                public typealias TableColumnSortComparator = KeyPathComparator<_DefaultIdentifiable>
                public typealias SelectionValue = Swift.Int
                public typealias TabValue = Swift.Int
                public var _identifiedView: Never { fatalError() }
            }
            """
        }

        // Default witnesses for recursive Body protocols (only members not already provided by SwiftUI).
        if !c.contains("extension Scene {\n    public var body: Never") {
            c += """

            extension Scene {
                public var body: Never { fatalError() }
            }
            extension Commands {
                public var body: Never { fatalError() }
            }
            extension ToolbarContent {
                public var body: Never { fatalError() }
            }
            extension TableRowContent {
                public typealias TableRowValue = _DefaultIdentifiable
                public var tableRowBody: Never { fatalError() }
            }
            extension TableColumnContent {
                public typealias TableRowValue = _DefaultIdentifiable
                public typealias TableColumnSortComparator = KeyPathComparator<_DefaultIdentifiable>
                public var tableColumnBody: Never { fatalError() }
            }
            extension _TableRowContentModifier {
                public var body: Never { fatalError() }
            }
            extension PickerContent {
                public typealias SelectionValue = Swift.Int
                public var _identifiedView: Never { fatalError() }
                public var body: Never { fatalError() }
            }
            extension SceneAccessoryContent {
                public var body: Never { fatalError() }
            }
            extension PrintContent {
                public var body: Never { fatalError() }
            }
            extension WidgetConfiguration {
                public var body: Never { fatalError() }
            }
            extension WidgetConfigurationModifier {
                public func body(content: WidgetConfigurationModifier_Content<Self>) -> Self.WidgetBody { fatalError() }
            }
            extension CompositorContent {
                public var body: Never { fatalError() }
                public var _viewRepresentation: Never { fatalError() }
            }
            extension ControlWidgetConfiguration {
                public var body: Never { fatalError() }
            }
            extension ControlWidgetConfigurationModifier {
                public func body(content: ControlWidgetConfigurationModifier_Content<Self>) -> Never { fatalError() }
            }
            extension ControlWidgetTemplate {
                public var body: Never { fatalError() }
            }
            extension ControlWidgetTemplateModifier {
                public func body(content: ControlWidgetTemplateModifier_Content<Self>) -> Never { fatalError() }
            }
            extension EditMenuContent {
                public var body: Never { fatalError() }
            }
            extension TabContent {
                public typealias TabValue = Swift.Int
                public var body: Never { fatalError() }
                public var _identifiedView: Never { fatalError() }
            }
            extension NavigationDestination {
                public var body: Never { fatalError() }
            }
            extension ButtonStyleConvertible {
                public var buttonStyleRepresentation: _DefaultButtonStyle { fatalError() }
            }
            extension _ScrollableContentProvider {
                public var scrollableContent: Never { fatalError() }
            }
            extension _SceneModifier {
                public func body(content: _SceneModifier_Content<Self>) -> Never { fatalError() }
            }
            """
        }

        // 6. Targeted structural fixes.
        c = c.replacingOccurrences(
            of: "public typealias _Body = AutomaticTextEditorStyle.Body",
            with: "public typealias _Body = EmptyView")
        // Remove duplicate _Body = EmptyView if CompactDatePickerStyle etc. already had one.
        c = c.replacingOccurrences(
            of: "    public typealias _Body = EmptyView\n    public typealias _Body = EmptyView",
            with: "    public typealias _Body = EmptyView")
        c = c.replacingOccurrences(
            of: "public struct InterpolationParameters<B>: Codable, Hashable, @unchecked Sendable {",
            with: "public struct InterpolationParameters: Codable, Hashable, @unchecked Sendable {")
        c = c.replacingOccurrences(
            of: "public struct AnimatedValueTrackBuilder: Codable, Hashable, @unchecked Sendable {",
            with: "public struct AnimatedValueTrackBuilder<A>: Codable, Hashable, @unchecked Sendable {")
        c = c.replacingOccurrences(
            of: "public struct ContentWithFooter<B>:",
            with: "public struct ContentWithFooter<B, C>:")
        c = c.replacingOccurrences(
            of: "where A == ContentHoverEffect<A>,",
            with: "where Self == ContentHoverEffect<A>,")
        c = c.replacingOccurrences(
            of: "where A == _OverlayViewHoverEffect<A, ContentHoverEffect<B>>,",
            with: "where Self == _OverlayViewHoverEffect<A, ContentHoverEffect<B>>,")
        c = c.replacingOccurrences(
            of: "where A == _DefaultOverlayViewHoverEffect<A>,",
            with: "where Self == _DefaultOverlayViewHoverEffect<A>,")
        c = c.replacingOccurrences(
            of: "where A == _BackgroundViewHoverEffect<A, B>,",
            with: "where Self == _BackgroundViewHoverEffect<A, B>,")
        c = c.replacingOccurrences(
            of: "where A == _BackgroundViewHoverEffect<A, ContentHoverEffect<B>>,",
            with: "where Self == _BackgroundViewHoverEffect<A, ContentHoverEffect<B>>,")
        c = c.replacingOccurrences(
            of: "where A == _DefaultBackgroundViewHoverEffect<A>,",
            with: "where Self == _DefaultBackgroundViewHoverEffect<A>,")
        c = c.replacingOccurrences(
            of: "where A == _OverlayViewHoverEffect<A, B>,",
            with: "where Self == _OverlayViewHoverEffect<A, B>,")
        c = c.replacingOccurrences(
            of: "public struct SliderMarkBuilder: Codable, Hashable, @unchecked Sendable {",
            with: "public struct SliderMarkBuilder<A>: Codable, Hashable, @unchecked Sendable {")
        if !c.contains("public struct SliderTickContentForEach<A: Swift.Sequence, B, C>: SliderTickContent {\n    public typealias Value = Swift.Double") {
            c = c.replacingOccurrences(
                of: "public struct SliderTickContentForEach<A: Swift.Sequence, B, C>: SliderTickContent {",
                with: "public struct SliderTickContentForEach<A: Swift.Sequence, B, C>: SliderTickContent {\n    public typealias Value = Swift.Double")
        }
        c = c.replacingOccurrences(
            of: "public struct TupleSliderTickContent<A, B>: SliderTickContent {",
            with: "public struct TupleSliderTickContent<A: BinaryFloatingPoint, B>: SliderTickContent {")
        c = c.replacingOccurrences(
            of: "public typealias Body = EmptyScene",
            with: "public typealias Body = Never")
        c = c.replacingOccurrences(
            of: "public var body: A.Body { get { fatalError() } }",
            with: "public var body: Never { get { fatalError() } }")
        c = c.replacingOccurrences(
            of: "public var currentValueLabel_v0: (some Sendable)? { get { fatalError() } }",
            with: "public var currentValueLabel_v0: Any? { get { return nil } }")
        c = c.replacingOccurrences(
            of: "extension ModifiedContent: WidgetConfigurationModifier where A: WidgetConfiguration,  B: WidgetConfigurationModifier {",
            with: "extension ModifiedContent: WidgetConfiguration where A: WidgetConfiguration,  B: WidgetConfigurationModifier {")
        if !c.contains("public struct EmptyView: Commands, CustomizableToolbarContent, EditMenuContent, SceneAccessoryContent, ToolbarContent {\n    public var body: Never") {
            c = c.replacingOccurrences(
                of: "public struct EmptyView: Commands, CustomizableToolbarContent, EditMenuContent, SceneAccessoryContent, ToolbarContent {",
                with: "public struct EmptyView: Commands, CustomizableToolbarContent, EditMenuContent, SceneAccessoryContent, ToolbarContent {\n    public var body: Never { fatalError() }")
        }
        if !c.contains("public struct PickerOption<A, B>: PickerContent {\n    public typealias SelectionValue") {
            c = c.replacingOccurrences(
                of: "public struct PickerOption<A, B>: PickerContent {",
                with: "public struct PickerOption<A, B>: PickerContent {\n    public typealias SelectionValue = Swift.Int")
        }
        if !c.contains("public struct TableColumnForEach<A: Swift.Sequence, B, C, D, E>: TableColumnContent {\n    public typealias TableRowValue") {
            c = c.replacingOccurrences(
                of: "public struct TableColumnForEach<A: Swift.Sequence, B, C, D, E>: TableColumnContent {",
                with: "public struct TableColumnForEach<A: Swift.Sequence, B, C, D, E>: TableColumnContent {\n    public typealias TableRowValue = _DefaultIdentifiable\n    public typealias TableColumnSortComparator = KeyPathComparator<_DefaultIdentifiable>")
        }
        c = c.replacingOccurrences(
            of: "public struct TableRow<A>: TableRowContent {",
            with: "public struct TableRow<A: Identifiable>: TableRowContent {")
        c = c.replacingOccurrences(
            of: "public typealias _ViewRepresentation = AutomaticTextEditorStyle.Body",
            with: "public typealias _ViewRepresentation = EmptyView")
        if !c.contains("public struct Content<A>: CompositorContent, ImmersiveSpaceContent, PrimitiveImmersiveSpaceContent {\n    public typealias _ViewRepresentation") {
            c = c.replacingOccurrences(
                of: "public struct Content<A>: CompositorContent, ImmersiveSpaceContent, PrimitiveImmersiveSpaceContent {",
                with: "public struct Content<A>: CompositorContent, ImmersiveSpaceContent, PrimitiveImmersiveSpaceContent {\n    public typealias _ViewRepresentation = EmptyView\n    public var _viewRepresentation: EmptyView { fatalError() }")
        }
        if !c.contains("public struct _LimitedAvailabilityCompositorContent: CompositorContent {\n    public typealias _ViewRepresentation") {
            c = c.replacingOccurrences(
                of: "public struct _LimitedAvailabilityCompositorContent: CompositorContent {\n    public var _viewRepresentation: EmptyView { fatalError() }",
                with: "public struct _LimitedAvailabilityCompositorContent: CompositorContent {\n    public typealias _ViewRepresentation = EmptyView\n    public var _viewRepresentation: EmptyView { fatalError() }")
            c = c.replacingOccurrences(
                of: "public struct _LimitedAvailabilityCompositorContent: CompositorContent {",
                with: "public struct _LimitedAvailabilityCompositorContent: CompositorContent {\n    public typealias _ViewRepresentation = EmptyView\n    public var _viewRepresentation: EmptyView { fatalError() }")
        }
        if !c.contains("public struct TupleSliderTickContent<A: BinaryFloatingPoint, B>: SliderTickContent {\n    public typealias Value = A") {
            c = c.replacingOccurrences(
                of: "public struct TupleSliderTickContent<A: BinaryFloatingPoint, B>: SliderTickContent {",
                with: "public struct TupleSliderTickContent<A: BinaryFloatingPoint, B>: SliderTickContent {\n    public typealias Value = A")
        }
        c = c.replacingOccurrences(
            of: "where  B1: View,  C1: SliderTrackContent,  A1.Stride: BinaryFloatingPoint",
            with: "where  B1: View,  C1: SliderTrackContent,  A1: BinaryFloatingPoint")
        c = c.replacingOccurrences(
            of: "where  B1: View,  C1: SliderTickContent,  A1.Stride: BinaryFloatingPoint",
            with: "where  B1: View,  C1: SliderTickContent,  A1: BinaryFloatingPoint")
        c = c.replacingOccurrences(
            of: "extension TabForEach where C == D.TabValue,  D: TabContent {",
            with: "extension TabForEach where A: Collection, C == D.TabValue,  D: TabContent {")
        c = c.replacingOccurrences(
            of: "extension TabForEach where D: TabContent {",
            with: "extension TabForEach where A: Collection, D: TabContent {")
        c = c.replacingOccurrences(
            of: "extension SliderTrackForEach: SliderTrackContent where C: SliderTrackContent {",
            with: "extension SliderTrackForEach: SliderTrackContent where A: Collection, C: SliderTrackContent {")
        c = c.replacingOccurrences(
            of: "public init<A1>(_ arg1: A, id: KeyPath<A1, B>, content: @escaping (A1) -> C) where A1 == A.Element { fatalError() }",
            with: "public init<A1>(_ arg1: A, id: KeyPath<A1, B>, content: @escaping (A1) -> C) where A: Swift.Sequence, A1 == A.Element { fatalError() }")
        c = c.replacingOccurrences(
            of: "extension OutlineGroup where C: View,  C == D,  E == DisclosureGroup<C, OutlineSubgroupChildren>,  A.Element: Identifiable {",
            with: "extension OutlineGroup where C: View,  C == D,  E == DisclosureGroup<C, OutlineSubgroupChildren> {")
        if !c.contains("public func preferenceValue<GenericA>(_ arg1: GenericA.Type) -> GenericA.Value where GenericA: HostPreferenceKey { fatalError() }") {
            var nshLines = c.components(separatedBy: "\n")
            for i in 0..<nshLines.count {
                if nshLines[i].hasPrefix("@_fixed_layout open class NSHostingView<A>:") {
                    nshLines[i] += "\n    public func preferenceValue<GenericA>(_ arg1: GenericA.Type) -> GenericA.Value where GenericA: HostPreferenceKey { fatalError() }"
                    break
                }
            }
            c = nshLines.joined(separator: "\n")
        }
        // Revert A-constraints that break extension constraints (e.g. ToolbarItem where A == () / String).
        c = c.replacingOccurrences(
            of: "public struct AnyTabContent<A: TabContent>: TabContent {",
            with: "public struct AnyTabContent<A>: TabContent {")
        c = c.replacingOccurrences(
            of: "public struct ControlWidgetConfigurationModifier_Content<A: ControlWidgetConfiguration>: ControlWidgetConfiguration {",
            with: "public struct ControlWidgetConfigurationModifier_Content<A>: ControlWidgetConfiguration {")
        c = c.replacingOccurrences(
            of: "public struct ControlWidgetTemplateModifier_Content<A: ControlWidgetTemplate>: ControlWidgetTemplate {",
            with: "public struct ControlWidgetTemplateModifier_Content<A>: ControlWidgetTemplate {")
        c = c.replacingOccurrences(
            of: "public struct EditMenuGroup<A: EditMenuContent>: EditMenuContent {",
            with: "public struct EditMenuGroup<A>: EditMenuContent {")
        c = c.replacingOccurrences(
            of: "public struct PushDestination<A: NavigationDestination, B>: NavigationDestination {",
            with: "public struct PushDestination<A, B>: NavigationDestination {")
        c = c.replacingOccurrences(
            of: "public struct ToolbarItem<A: ToolbarContent, B>: ToolbarContent {",
            with: "public struct ToolbarItem<A, B>: ToolbarContent {")
        c = c.replacingOccurrences(
            of: "public struct ToolbarItemGroup<A: ToolbarContent>: ToolbarContent {",
            with: "public struct ToolbarItemGroup<A>: ToolbarContent {")
        c = c.replacingOccurrences(
            of: "public struct ToolbarOverflowMenu<A: ToolbarContent>: CustomizableToolbarContent, ToolbarContent {",
            with: "public struct ToolbarOverflowMenu<A>: CustomizableToolbarContent, ToolbarContent {")
        c = c.replacingOccurrences(
            of: "public struct ToolbarTitleMenu<A: ToolbarContent>: CustomizableToolbarContent, ToolbarContent {",
            with: "public struct ToolbarTitleMenu<A>: CustomizableToolbarContent, ToolbarContent {")
        c = c.replacingOccurrences(
            of: "public struct WidgetConfigurationModifier_Content<A: WidgetConfiguration>: WidgetConfiguration {",
            with: "public struct WidgetConfigurationModifier_Content<A>: WidgetConfiguration {")
        c = c.replacingOccurrences(
            of: "public struct _DisabledPickerContent<A: PickerContent>: PickerContent {",
            with: "public struct _DisabledPickerContent<A>: PickerContent {")
        c = c.replacingOccurrences(
            of: "public struct _KeyboardShortcutPickerContent<A: PickerContent>: PickerContent {",
            with: "public struct _KeyboardShortcutPickerContent<A>: PickerContent {")
        c = c.replacingOccurrences(
            of: "public struct _OnHoverPickerContent<A: PickerContent>: PickerContent {",
            with: "public struct _OnHoverPickerContent<A>: PickerContent {")
        c = c.replacingOccurrences(
            of: "public struct _SceneModifier_Content<A: Scene>: Scene {",
            with: "public struct _SceneModifier_Content<A>: Scene {")
        c = c.replacingOccurrences(
            of: "extension TabForEach where B == A.Element.ID,  D: TabContent,  A.Element: Identifiable {",
            with: "extension TabForEach where A: Collection, B == A.Element.ID, D: TabContent, A.Element: Identifiable {")
        c = c.replacingOccurrences(
            of: "extension TableColumn where A == B.Compared,  D == Text {",
            with: "extension TableColumn where B: SortComparator, A == B.Compared, D == Text {")
        c = c.replacingOccurrences(
            of: "extension SequenceGesture.Value where A.Value: Equatable,  B.Value: Equatable {",
            with: "extension SequenceGesture.Value where A: Gesture, B: Gesture, A.Value: Equatable, B.Value: Equatable {")
        c = c.replacingOccurrences(
            of: "public init(value: Binding<Measurement<B>>, bounds: ClosedRange<Measurement<B>>?, format: Measurement<B>.FormatStyle?, label: () -> A, onEditingChanged: @escaping (Swift.Bool) -> ()) { fatalError() }",
            with: "public init(value: Binding<Measurement<B>>, bounds: ClosedRange<Measurement<B>>?, format: Measurement<B>.FormatStyle?, label: () -> A, onEditingChanged: @escaping (Swift.Bool) -> ()) where B: Dimension { fatalError() }")
        if !c.contains("public struct _LimitedAvailabilityCompositorContent: CompositorContent {\n    public typealias _ViewRepresentation") {
            c = c.replacingOccurrences(
                of: "public struct _LimitedAvailabilityCompositorContent: CompositorContent {",
                with: "public struct _LimitedAvailabilityCompositorContent: CompositorContent {\n    public typealias _ViewRepresentation = EmptyView\n    public var _viewRepresentation: EmptyView { fatalError() }")
        }
        for style in ["Compact", "Default", "Field", "Graphical", "StepperField", "Wheel"] {
            let hdr = "public struct \(style)DatePickerStyle: DatePickerStyle {"
            if !c.contains("\(hdr)\n    public typealias _Body = EmptyView") {
                c = c.replacingOccurrences(of: hdr, with: "\(hdr)\n    public typealias _Body = EmptyView")
            }
        }
        // Check `where` clause removal on generic params: check usage ONLY before ` where `.
        c = c.replacingOccurrences(
            of: "A.ReadableDocument.Reader.Source",
            with: "A.Reader.Source")
        c = c.replacingOccurrences(
            of: "A.WritableDocument.Writer.Destination",
            with: "A.Writer.Destination")
        c = c.replacingOccurrences(
            of: "extension OutlineGroup where B == A.Element.ID,  C: TableRowContent,",
            with: "extension OutlineGroup where A: RandomAccessCollection, A.Element: Identifiable, B == A.Element.ID,  C: TableRowContent,")
        c = c.replacingOccurrences(
            of: "extension OutlineGroup where B == A.Element.ID,  C: View,",
            with: "extension OutlineGroup where C: View,")
        c = c.replacingOccurrences(
            of: "public init<A1>(_ arg1: A1, id: KeyPath<A1, B>, children: KeyPath<A1, A?>, content: @escaping (A1) -> C) where A1 == A.Element { fatalError() }",
            with: "public init<A1>(_ arg1: A1, id: KeyPath<A1, B>, children: KeyPath<A1, A?>, content: @escaping (A1) -> C) where A: RandomAccessCollection, A1 == A.Element { fatalError() }")
        c = c.replacingOccurrences(
            of: "public init<A1>(_ arg1: A, id: KeyPath<A1, B>, children: KeyPath<A1, A?>, content: @escaping (A1) -> C) where A1 == A.Element { fatalError() }",
            with: "public init<A1>(_ arg1: A, id: KeyPath<A1, B>, children: KeyPath<A1, A?>, content: @escaping (A1) -> C) where A: RandomAccessCollection, A1 == A.Element { fatalError() }")
        c = c.replacingOccurrences(
            of: "public init<A1>(_ arg1: A1, children: KeyPath<A1, A?>, content: @escaping (A1) -> C) where  A1: Identifiable,  A1 == A.Element { fatalError() }",
            with: "public init<A1>(_ arg1: A1, children: KeyPath<A1, A?>, content: @escaping (A1) -> C) where A: RandomAccessCollection, A1: Identifiable, A1 == A.Element { fatalError() }")
        c = c.replacingOccurrences(
            of: "public init<A1>(_ arg1: A, children: KeyPath<A1, A?>, expandedElements: Binding<Set<B>>, content: @escaping (A1) -> C) where  A1: Identifiable,  A1 == A.Element { fatalError() }",
            with: "public init<A1>(_ arg1: A, children: KeyPath<A1, A?>, expandedElements: Binding<Set<B>>, content: @escaping (A1) -> C) where A: RandomAccessCollection, A1: Identifiable, A1 == A.Element { fatalError() }")
        c = c.replacingOccurrences(
            of: "public init<A1>(_ arg1: A, children: KeyPath<A1, A?>, content: @escaping (A1) -> C) where  A1: Identifiable,  A1 == A.Element { fatalError() }",
            with: "public init<A1>(_ arg1: A, children: KeyPath<A1, A?>, content: @escaping (A1) -> C) where A: RandomAccessCollection, A1: Identifiable, A1 == A.Element { fatalError() }")
        c = c.replacingOccurrences(
            of: "public struct FetchRequest<A>: DynamicProperty {",
            with: "public struct FetchRequest<A: NSFetchRequestResult>: DynamicProperty {")
        c = c.replacingOccurrences(
            of: "public struct FetchedResults<A>:",
            with: "public struct FetchedResults<A: NSFetchRequestResult>:")
        c = c.replacingOccurrences(
            of: "public struct SectionedFetchRequest<A, B>:",
            with: "public struct SectionedFetchRequest<A: Hashable, B: NSFetchRequestResult>:")
        c = c.replacingOccurrences(
            of: "public struct SectionedFetchResults<A, B>:",
            with: "public struct SectionedFetchResults<A: Hashable, B: NSFetchRequestResult>:")
        c = c.replacingOccurrences(
            of: "public struct SliderTick<A: Comparable>: Comparable, Equatable, Identifiable, SliderTickContent, SliderTrackContent {",
            with: "public struct SliderTick<A: BinaryFloatingPoint>: Comparable, Equatable, Identifiable, SliderTickContent, SliderTrackContent {")
        c = c.replacingOccurrences(
            of: "public func makeIterator() -> some Sendable { fatalError() }",
            with: "public func makeIterator() -> IndexingIterator<[Any]> { fatalError() }")
        c = c.replacingOccurrences(
            of: "public static func reduce((), ()) -> () {}",
            with: "public static func reduce(_ arg1: (), _ arg2: ()) -> () {}")
        c = c.replacingOccurrences(of: "Set<Any>", with: "Set<AnyHashable>")
        c = c.replacingOccurrences(of: "[SliderTick<Any>]", with: "[SliderTick<Swift.Double>]")

        // Fix structs conforming to non-View recursive Body protocols whose body/tableRowBody/tableColumnBody
        // was emitted as `some View` or `Any`.
        let nonViewBodyProtocols: Set<String> = [
            "Commands", "ToolbarContent", "_TableRowContentModifier", "PrintContent",
            "TableRowContent", "TableColumnContent", "SceneAccessoryContent", "EditMenuContent",
            "PickerContent", "CompositorContent", "WidgetConfiguration",
            "ControlWidgetConfiguration", "ControlWidgetTemplate", "NavigationDestination",
            "TabContent", "Scene",
        ]
        var outLines = c.components(separatedBy: "\n")
        var activeNonViewStruct = false
        var braceDepth = 0
        var structStartDepth = -1
        for i in 0..<outLines.count {
            let line = outLines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !activeNonViewStruct && trimmed.hasPrefix("public struct ") && trimmed.contains(":") && trimmed.contains("{") {
                if let colonIdx = trimmed.firstIndex(of: ":"), let braceIdx = trimmed.firstIndex(of: "{") {
                    let confPart = String(trimmed[trimmed.index(after: colonIdx)..<braceIdx])
                    let confs = confPart.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    if confs.contains(where: { nonViewBodyProtocols.contains($0) }) && !confs.contains("View") {
                        activeNonViewStruct = true
                        structStartDepth = braceDepth
                    }
                }
            }
            if activeNonViewStruct && braceDepth == structStartDepth + 1 {
                if line.contains("public var body: some View { get { fatalError() } }") {
                    outLines[i] = line.replacingOccurrences(of: "some View", with: "Never")
                } else if line.contains("public var body: Any { get { fatalError() } }") {
                    outLines[i] = line.replacingOccurrences(of: "Any", with: "Never")
                } else if line.contains("public var tableRowBody: Any { get { fatalError() } }") {
                    outLines[i] = line.replacingOccurrences(of: "Any", with: "Never")
                } else if line.contains("public var tableColumnBody: Any { get { fatalError() } }") {
                    outLines[i] = line.replacingOccurrences(of: "Any", with: "Never")
                }
            }
            for ch in line {
                if ch == "{" { braceDepth += 1 }
                else if ch == "}" {
                    braceDepth -= 1
                    if activeNonViewStruct && braceDepth == structStartDepth {
                        activeNonViewStruct = false
                        structStartDepth = -1
                    }
                }
            }
        }
        c = outLines.joined(separator: "\n")

        // 7. Strip unused generic parameters (A1, B1, C1, ...) from init/func lines.
        c = stripUnusedGenericParams(c)
        return c
    }

    private static func splitTopLevelCommas(_ s: String) -> [String] {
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

    private static func stripUnusedGenericParams(_ code: String) -> String {
        guard let headerRegex = try? NSRegularExpression(
            pattern: "(?:func\\s+[A-Za-z0-9_`]+|init)<([A-Za-z0-9_,\\s]+)>", options: []) else {
            return code
        }
        let lines = code.components(separatedBy: "\n")
        func normalizeInitSig(_ s: String) -> String {
            var k = s.components(separatedBy: " {").first?.trimmingCharacters(in: .whitespaces) ?? s
            k = k.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            k = k.replacingOccurrences(of: "\\b[A-Z]1\\b", with: "T1", options: .regularExpression)
            return k
        }
        // First pass: record all unstripped init signatures per enclosing block.
        var unstrippedInits = Set<String>()
        var tmpStack = [String]()
        var tmpDepth = 0
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("public init") {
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
            if (line.contains("public init<") || line.contains("public func ")) && !line.contains("~Copyable") {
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
            if trimmed.hasPrefix("public init") {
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
