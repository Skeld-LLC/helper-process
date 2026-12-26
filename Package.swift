// swift-tools-version: 6.0
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import PackageDescription

// The module is HelperProcessKit, not HelperProcess: a module and a type with one name cannot both be named in full.
let package = Package(
    name: "helper-process",
    platforms: [.macOS(.v13)],
    products: [.library(name: "HelperProcessKit", targets: ["HelperProcessKit"])],
    targets: [
        .target(name: "HelperProcessKit"),
        .testTarget(name: "HelperProcessKitTests", dependencies: ["HelperProcessKit"]),
    ]
)
