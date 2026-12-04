// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SharpSpatialSDK",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "SharpSpatialSDK", targets: ["SharpSpatialSDK"]),
        .library(name: "SharpSpatialDemoSupport", targets: ["SharpSpatialDemoSupport"])
    ],
    targets: [
        .target(name: "SharpLayerGeometry"),
        .target(
            name: "SharpSpatialDemoSupport",
            dependencies: ["SharpSpatialSDK"],
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .target(
            name: "SharpSpatialSDK",
            dependencies: ["SharpLayerGeometry"],
            resources: [.process("Shaders.metal"), .copy("PrivacyInfo.xcprivacy")]
        )
    ],
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx17
)
