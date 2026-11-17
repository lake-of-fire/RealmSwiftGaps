// swift-tools-version: 5.8
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "RealmSwiftGaps",
    platforms: [.macOS(.v12), .iOS(.v15)],
    products: [
        .library(
            name: "RealmSwiftGaps",
            type: .dynamic,
            targets: ["RealmSwiftGaps"]),
    ],
    dependencies: [
//        .package(url: "https://github.com/lake-of-fire/RealmBinary.git", branch: "main"),
        // The private begin-ticket/version-witness contract is reviewed against
        // this Main SDK fork. Requalify ownership before changing its revision.
        .package(url: "https://github.com/aehlke/realm-swift.git", revision: "942d071312a56e12f320e4a12dfd05dadde67a55"),
    ],
    targets: [
        .target(
            name: "RealmSwiftGaps",
            dependencies: [
//                .product(name: "RealmSwift", package: "RealmBinary"),
                .product(name: "RealmSwift", package: "realm-swift"),
            ]),
        .testTarget(
            name: "RealmSwiftGapsTests",
            dependencies: [
                "RealmSwiftGaps",
                .product(name: "RealmSwift", package: "realm-swift"),
            ]),
    ]
)
