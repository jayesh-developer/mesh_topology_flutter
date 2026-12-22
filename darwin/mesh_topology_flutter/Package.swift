// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "mesh_topology_flutter",
    platforms: [
        .iOS("13.0")
    ],
    products: [
        .library(name: "mesh-topology-flutter", targets: ["mesh_topology_flutter"])
    ],
    dependencies: [],
    targets: [
        .target(
            name: "mesh_topology_flutter",
            dependencies: [],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ]
        )
    ]
)
