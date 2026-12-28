// swift-tools-version: 5.10
import PackageDescription

let core = Target.Dependency.product(name: "HubCore", package: "HubCore")
let package = Package(
    name: "Arrive",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Arrive", targets: ["Arrive"]),
        .executable(name: "arrivectl", targets: ["arrivectl"]),
        .executable(name: "ArriveActions", targets: ["ArriveActions"]),
        .executable(name: "ArriveChromeHost", targets: ["ArriveChromeHost"]),
        .executable(name: "ArriveMediaHost", targets: ["ArriveMediaHost"])
    ],
    dependencies: [.package(path: "Packages/HubCore")],
    targets: [
        .target(name: "ArriveIPC", dependencies: [core]),
        .target(name: "ArriveAudio", linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("CoreAudio"), .linkedFramework("Security")]),
        .executableTarget(name: "arrivectl", dependencies: [core, "ArriveIPC"], path: "CLI"),
        .executableTarget(name: "Arrive", dependencies: [core, "ArriveIPC", "ArriveAudio"], path: "App"),
        .executableTarget(name: "ArriveChromeHost", dependencies: [core, "ArriveIPC"],
                          path: "Integrations/chrome/Host"),
        .executableTarget(name: "ArriveMediaHost", dependencies: [core, "ArriveIPC"],
                          path: "Integrations/chrome/MediaHost"),
        .executableTarget(name: "ArriveActions", dependencies: [core, "ArriveIPC"],
                          path: "Integrations/github-actions", exclude: ["README.md"]),
        .testTarget(name: "ActionsProducerTests", dependencies: [core, "ArriveIPC", "ArriveActions"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "ChromeHostTests", dependencies: [core, "ArriveIPC", "ArriveChromeHost", "ArriveMediaHost"]),
        .testTarget(name: "ArriveIPCTests", dependencies: [core, "ArriveIPC"]),
        .target(name: "WaveCPUDSP", path: "Tests/Audio/WaveCPUDSP"),
        .testTarget(name: "ArriveAppTests", dependencies: [core, "WaveCPUDSP", "ArriveIPC", "Arrive", "ArriveChromeHost", "ArriveActions"])
    ],
    cxxLanguageStandard: .cxx17
)
