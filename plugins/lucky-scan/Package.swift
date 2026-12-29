// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LuckyScan",
    platforms: [.iOS(.v15)],
    products: [
        .library(
            name: "LuckyScan",
            targets: ["LuckyScanPlugin"])
    ],
    dependencies: [
        .package(url: "https://github.com/ionic-team/capacitor-swift-pm.git", exact: "8.6.0")
    ],
    targets: [
        .target(
            name: "LuckyScanPlugin",
            dependencies: [
                .product(name: "Capacitor", package: "capacitor-swift-pm")
            ],
            path: "ios/Sources/LuckyScanPlugin")
    ]
)
