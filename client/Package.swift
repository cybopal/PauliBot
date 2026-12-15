// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PauliBot",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "paulibot", targets: ["paulibot"])],
    targets: [
        // PauliBot macOS client: floating panel, voice input, Accessibility/Screen Recording observation, desktop actions, and in-process device link.
        .executableTarget(
            name: "paulibot",
            dependencies: ["CFVAD", "CL10nFallback"],
            resources: [.process("Resources")],
            swiftSettings: [.unsafeFlags(["-Onone"], .when(configuration: .debug))]
        ),
        // Embeds single-source en.lproj/Localizable.strings at compile time so standalone unbundled binaries fall back to English without crashing.
        .target(
            name: "CL10nFallback",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(["-std=c23"])]
        ),
        // WebRTC Voice Activity Detection (libfvad) vendored C sources; see Sources/CFVAD/README-vendored.md.
        .target(name: "CFVAD", exclude: ["LICENSE", "AUTHORS", "PATENTS", "README-vendored.md"], publicHeadersPath: "include",
                cSettings: [.headerSearchPath("src"), .headerSearchPath("src/vad"), .headerSearchPath("src/signal_processing")]),
    ]
)
