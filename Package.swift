// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "fg60",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "fg60",
            path: "Sources/fg60",
            swiftSettings: [.unsafeFlags(["-swift-version", "5"])],
            // Embedded Info.plist: macOS kills a process that opens a camera/mic without usage strings.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Info.plist"])]
        )
    ]
)
