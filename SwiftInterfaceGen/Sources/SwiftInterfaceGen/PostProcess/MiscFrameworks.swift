import Foundation

extension SwiftInterfaceGen {
    static func postProcessMiscFrameworksEarly(_ code: String, parser: Parser) -> String {
        var c = code
        if parser.defaultModule == "CoreTransferable",
           c.contains("public protocol TransferRepresentation"),
           !c.contains("extension Never: TransferRepresentation") {
            c += """
            
            public struct _MockTransferableItem: Transferable {
                public static var transferRepresentation: Never { fatalError() }
            }
            extension Never: TransferRepresentation {
                public typealias Item = _MockTransferableItem
                public var body: Never { fatalError() }
                public static func _decomposedTransferRepresentation(_ arg1: _TransferRepresentationValue<Never>, inputs: _TransferRepresentationInputs) -> _TransferRepresentationOutputs { fatalError() }
            }
            
            """
        }

        if parser.defaultModule == "FoundationModels",
           c.contains("extension Tool where Self.Arguments == Decimal"),
           !c.contains("extension Foundation.Decimal:") {
            c += """
            
            extension Foundation.Decimal: ConvertibleFromGeneratedContent, ConvertibleToGeneratedContent, Generable, InstructionsRepresentable, PromptRepresentable {
                public typealias PartiallyGenerated = Self
                public init(_ arg1: GeneratedContent) throws { fatalError() }
                public var generatedContent: GeneratedContent { get { fatalError() } }
                public var instructionsRepresentation: Instructions { get { fatalError() } }
                public var promptRepresentation: Prompt { get { fatalError() } }
                public static var generationSchema: GenerationSchema { get { fatalError() } }
            }
            
            """
        }

        if parser.defaultModule == "_StoreKit_SwiftUI",
           c.contains("public protocol StoreContent"),
           !c.contains("extension Never: StoreContent") {
            c += """
            
            extension Never: StoreContent {
                public var body: Never { fatalError() }
                public var _identifiedContent: IdentifiedStoreContent<SwiftUI.EmptyView> { fatalError() }
            }
            
            """
        }

        // CoreContext types (CCItemMessage/CCItemContent/etc.) are provided via
        // ModelCatalogRuntimeInterface_bridge.h so they mangle as `__C.*` (`So...`).
        if parser.defaultModule == "ModelCatalogRuntime" {
            // CascadeSetProviding declares `associatedtype Content: Hashable`; its conformer and
            // CascadeSetChange's generic parameter need the same bound, and Content must be a
            // primary associated type for `any CascadeSetProviding<RequestedUseCase>`.
            c = c.replacingOccurrences(of: "public struct CascadeSetProvider<A>: CascadeSetProviding {", with: "public struct CascadeSetProvider<A: Hashable>: CascadeSetProviding {")
            c = c.replacingOccurrences(of: "public struct CascadeSetProvider<A: Equatable>: CascadeSetProviding {", with: "public struct CascadeSetProvider<A: Hashable>: CascadeSetProviding {")
            c = c.replacingOccurrences(of: "public enum CascadeSetChange<A>: Hashable {", with: "public enum CascadeSetChange<A: Hashable>: Hashable {")
            c = c.replacingOccurrences(of: "public protocol CascadeSetProviding {", with: "public protocol CascadeSetProviding<Content> {")
        }

        if parser.defaultModule == "TokenGenerationInference" {
            c = c.replacingOccurrences(
                of: "buildDecoder: (@escaping (any DeterministicLanguageModelProtocol) -> any DeterministicLanguageModelProtocol) async throws -> any SamplingDecoder",
                with: "buildDecoder: ((any DeterministicLanguageModelProtocol) -> any DeterministicLanguageModelProtocol) async throws -> any SamplingDecoder"
            )
            c = c.replacingOccurrences(
                of: "public class LookupLanguageModel<A>: DeterministicLanguageModelProtocol",
                with: "public class LookupLanguageModel<A: LookupNodeState>: DeterministicLanguageModelProtocol"
            )
            c = c.replacingOccurrences(
                of: "public final var swizzler: FileBackedSwizzler { get { fatalError() } }",
                with: "public final var swizzler: FileBackedSwizzler { _read { fatalError() } }"
            )
            c = c.replacingOccurrences(
                of: "@_fixed_layout public class EncodedEmbeddingDataArray {\n",
                with: "@_fixed_layout public class EncodedEmbeddingDataArray {\n    public final func getEncodedImage(at: Swift.Int32, withHandler: (_EncodedEmbeddingData) -> ()) -> () {}\n"
            )
        }
        return c
    }

    static func postProcessIdentityDocumentServices(_ code: String, parser: Parser) -> String {
        var c = code
        if parser.defaultModule == "IdentityDocumentServices" {
            // CoreIDVShared.OpenID4VPRequestEnvelope.ExchangeProtocol is an enum (`O` in ABI),
            // not a struct (`V`); annotate so stub builders emit `enum` and match all 3 ABI symbols.
            if c.contains("CoreIDVShared.OpenID4VPRequestEnvelope.ExchangeProtocol")
                && !c.contains("// @stub-kind: enum CoreIDVShared.OpenID4VPRequestEnvelope.ExchangeProtocol") {
                c += "\n// @stub-kind: enum CoreIDVShared.OpenID4VPRequestEnvelope.ExchangeProtocol\n"
            }
        }
        return c
    }

    static func postProcessMiscFrameworksLate(_ code: String, parser: Parser) -> String {
        var c = code
        if parser.defaultModule == "RealityFoundation" {
            c = c.replacingOccurrences(
                of: "public struct FromToByAnimation<A>: AnimationDefinition {",
                with: "public struct FromToByAnimation<A: AnimatableData>: AnimationDefinition {")
            c = c.replacingOccurrences(
                of: "public struct SampledAnimation<A>: AnimationDefinition {",
                with: "public struct SampledAnimation<A: AnimatableData>: AnimationDefinition {")
            if !c.contains("extension SIMD2: AnimatableData") {
                c += """

                extension SIMD2: AnimatableData where Scalar == Float {}
                extension SIMD3: AnimatableData where Scalar == Float {}
                extension SIMD4: AnimatableData where Scalar == Float {}
                extension simd_quatf: AnimatableData {}

                """
            }
        }
        if parser.defaultModule == "SuggestedActions" {
            if c.contains("AssistantActionSuggestion.ModalSchemaContext.ActionSchema")
                && !c.contains("// @stub-kind: enum AssistantActionSuggestion.ModalSchemaContext.ActionSchema") {
                c += "\n// @stub-kind: enum AssistantActionSuggestion.ModalSchemaContext.ActionSchema\n"
            }
            if !c.contains("func suggestedActionsLayout(") {
                c += """

                extension SwiftUI.View {
                    public func suggestedActionsLayout(_ arg1: SwiftUI.Axis) -> some SwiftUI.View { EmptyView() }
                }

                """
            }
        }

        if parser.defaultModule == "CompositorServices" {
            c = c.replacingOccurrences(
                of: "public struct __C_cp_tracking_area_identifier: Hashable, Codable, Sendable {}\n",
                with: "")
            c = c.replacingOccurrences(
                of: "public struct __C_cp_tracking_area_identifier: Hashable, Codable, Sendable {}",
                with: "")
            c = c.replacingOccurrences(of: "__C.cp_tracking_area_identifier", with: "cp_tracking_area_identifier")
            c = c.replacingOccurrences(of: "__C.cp_layer_renderer_configuration_error_code", with: "cp_layer_renderer_configuration_error_code")
        }

        if parser.defaultModule == "_DeviceActivity_SwiftUI" {
            c = c.replacingOccurrences(
                of: "public func next() async -> Any? { return nil }",
                with: "public func next() async -> B? { return nil }")
            if !c.contains("extension DeviceActivity.DeviceActivityFilter.SegmentInterval") {
                c += """

                @available(macOS, unavailable)
                extension DeviceActivity.DeviceActivityFilter.SegmentInterval {
                    public var rawValue: Swift.Int { get { fatalError() } }
                    public init(_ arg1: Swift.Int, _ arg2: Foundation.DateInterval) { fatalError() }
                }

                """
            }
        }

        if parser.defaultModule == "TelephonyMessagingKit" {
            c = c.replacingOccurrences(
                of: "associatedtype Reply: Decodable",
                with: "associatedtype Reply: Codable")
            c = c.replacingOccurrences(
                of: "public struct XPCPeerMessage<A>: Codable, Hashable, @unchecked Sendable {",
                with: "public struct XPCPeerMessage<A: XPCMessage>: Codable, Hashable, @unchecked Sendable {")
            c = c.replacingOccurrences(
                of: "public func replySuccess() -> () {}",
                with: "public func replySuccess() -> () where A.Reply == Swift.Never {}")
            c = c.replacingOccurrences(
                of: "public func reply(_ arg1: @Sendable (A) throws -> Any) -> () { fatalError() }",
                with: "public func reply(_ arg1: @Sendable (A) throws -> A.Reply) -> () { fatalError() }")
            c = c.replacingOccurrences(
                of: "public func reply(_ arg1: @escaping @Sendable (A) async throws -> Any) -> () { fatalError() }",
                with: "public func reply(_ arg1: @escaping @Sendable (A) async throws -> A.Reply) -> () { fatalError() }")
            c = c.replacingOccurrences(
                of: "public func reply(returning: Any) -> () {}",
                with: "public func reply(returning: A.Reply) -> () {}")
            if !c.contains("GenericA: Messaging.Message, GenericA.Reply == Swift.Never { fatalError() }") {
                c = c.replacingOccurrences(
                    of: "public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) async throws -> ()) -> () where GenericA: Messaging.Message { fatalError() }",
                    with: """
                    public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) async throws -> ()) -> () where GenericA: Messaging.Message { fatalError() }
                            public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) async throws -> ()) -> () where GenericA: Messaging.Message, GenericA.Reply == Swift.Never { fatalError() }
                    """)
                c = c.replacingOccurrences(
                    of: "public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) throws -> ()) -> () where GenericA: Messaging.Message { fatalError() }",
                    with: """
                    public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) throws -> ()) -> () where GenericA: Messaging.Message { fatalError() }
                            public final func setIncomingMessageHandler<GenericA>(_ arg1: @escaping @Sendable (XPCPeerMessage<GenericA>) throws -> ()) -> () where GenericA: Messaging.Message, GenericA.Reply == Swift.Never { fatalError() }
                    """)
            }
            c = c.replacingOccurrences(
                of: "where GenericA: Messaging.Message {}",
                with: "where GenericA: Messaging.Message, GenericA.Reply == Swift.Never {}")
        }

        if parser.defaultModule == "BackgroundAssets" {
            for shadow in [
                "public struct __C_BAContentRequest: Hashable, Codable, Sendable {}\n",
                "public struct __C_BASizeCalculationMethod: Hashable, Codable, Sendable {}\n",
                "public typealias BAContentRequest = __C_BAContentRequest\n",
                "public typealias BASizeCalculationMethod = __C_BASizeCalculationMethod\n",
            ] {
                c = c.replacingOccurrences(of: shadow, with: "")
            }
            if c.contains("ManagedBackgroundAssets.DownloadPolicy")
                && !c.contains("// @stub-kind: enum ManagedBackgroundAssets.DownloadPolicy") {
                c += "\n// @stub-kind: enum ManagedBackgroundAssets.DownloadPolicy\n"
            }
            c = c.replacingOccurrences(
                of: "public protocol ManagedDownloaderExtension: BADownloaderExtension {",
                with: "public protocol ManagedDownloaderExtension: BADownloaderExtension where Self.Configuration: ManagedDownloaderExtensionConfiguration {")
            c = c.replacingOccurrences(
                of: "public struct ManagedDownloaderExtension_ExtensionFoundation {\n    public protocol AppExtension {\n        associatedtype Configuration: ManagedDownloaderExtensionConfiguration\n    }\n}\n",
                with: "")
        }

        if parser.defaultModule == "_AppIntents_AppKit" {
            c = c.replacingOccurrences(
                of: "public struct __C_NSImageSymbolConfiguration: Hashable, Codable, Sendable {}\n",
                with: "")
            c = c.replacingOccurrences(
                of: "public struct __C_NSImageSymbolConfiguration: Hashable, Codable, Sendable {}",
                with: "")
            if !c.contains("extension AppIntents.DisplayRepresentation.Image") {
                c += """

                extension AppIntents.DisplayRepresentation.Image {
                    public init?(systemName: Swift.String, foregroundColor: NSColor?, backgroundColor: NSColor?, symbolConfiguration: NSImage.SymbolConfiguration?) { return nil }
                    public init?(systemName: Swift.String, tintColor: NSColor?, symbolConfiguration: NSImage.SymbolConfiguration?) { return nil }
                }

                """
            }
        }
        return c
    }
}
