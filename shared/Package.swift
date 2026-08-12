// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "AnytimeRecoderShared",
    platforms: [
        .iOS(.v16),
    ],
    products: [
        .library(
            name: "AnytimeRecoderShared",
            targets: ["AnytimeRecoderShared"],
        ),
    ],
    dependencies: [
        .package(
            url: "https://github.com/RevenueCat/purchases-hybrid-common",
            exact: "17.46.0",
        ),
        .package(
            url: "https://github.com/googleads/swift-package-manager-google-mobile-ads",
            from: "11.0.0",
        ),
    ],
    targets: [
        .binaryTarget(
            name: "shared",
            path: "build/XCFrameworks/current/shared.xcframework",
        ),
        .target(
            name: "AnytimeRecoderShared",
            dependencies: [
                .target(name: "shared"),
                .product(
                    name: "PurchasesHybridCommon",
                    package: "purchases-hybrid-common",
                ),
                .product(
                    name: "GoogleMobileAds",
                    package: "swift-package-manager-google-mobile-ads",
                ),
            ],
        ),
    ],
)
