// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Murmur",
    platforms: [.macOS("26.0")],
    dependencies: [
        // Parakeet speech engine runtime (Apache-2.0), pinned to the version the
        // 2026-11-04 accuracy audit measured (tag 0.18.2, commit e396cf7).
        // traits: [] leaves out text-to-speech, speaker diarization and the
        // prebuilt NeMo text-normalization binary; Sona uses speech-to-text only.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.2", traits: []),
    ],
    targets: [
        // Cohere speech engine runtime: transcribe.cpp 0.6.0 (MIT), the engine
        // library of the Handy dictation app, as its release's own prebuilt
        // framework. The checksum is the SHA-256 of that zip.
        .binaryTarget(
            name: "CTranscribe",
            url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/TranscribeCpp.xcframework.zip",
            checksum: "f28118bb9223a5165319fff039af5ba0c8d645b55840ea9644c7d9ca88363ccd"),
        // Converts AVFAudio's Objective-C exceptions into Swift errors.
        .target(name: "SonaObjC", path: "Sources/SonaObjC"),
        .executableTarget(
            name: "Murmur",
            dependencies: [
                "SonaObjC",
                "CTranscribe",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/Murmur",
            // Retired second-hotkey, screen capture and computer-control code is not shipped.
            exclude: [
                "AssistantAXReadPolicy.swift",
                "AssistantAccessibilityPreparation.swift",
                "AssistantActions.swift",
                "AssistantActionsSelfTest.swift",
                "AssistantCaptureDeadline.swift",
                "AssistantCapturePolicy.swift",
                "AssistantClickDiagnostics.swift",
                "AssistantClickSelfTest.swift",
                "AssistantCursor.swift",
                "AssistantHandoffSelfTest.swift",
                "AssistantLaunchDispatch.swift",
                "AssistantModelMenu.swift",
                "AssistantPanel.swift",
                "AssistantScreenCapture.swift",
                "AssistantSemanticSearch.swift",
                "AssistantSurfaceSelfTest.swift",
                "AssistantWait.swift",
                "AssistantWindowPolicy.swift",
            ],
            swiftSettings: [.swiftLanguageMode(.v5)],
            // bundle.sh puts CTranscribe.framework in Contents/Frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        )
    ]
)
