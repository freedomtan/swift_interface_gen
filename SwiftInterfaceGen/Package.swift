// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SwiftInterfaceGen",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "swift-interface-gen", targets: ["SwiftInterfaceGen"])
    ],
    targets: [
        // Loads libswiftDemangle.dylib at runtime via dlopen/dlsym and exposes
        // swift_demangle_flat/swift_demangle_ast as C symbols; SwiftInterfaceGen links against
        // them with @_silgen_name rather than importing this module.
        .target(
            name: "CDemangleWrapper",
            cxxSettings: [.unsafeFlags(["-std=c++11"])]
        ),
        .executableTarget(
            name: "SwiftInterfaceGen",
            dependencies: ["CDemangleWrapper"],
            exclude: ["README.md"],
            linkerSettings: [.linkedLibrary("c++")]
        ),
        .testTarget(
            name: "SwiftInterfaceGenTests",
            dependencies: ["SwiftInterfaceGen"]
        )
    ]
)
