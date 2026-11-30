import ProjectDescription

let bundleIdPrefix = "dev.mtmcapital.hermes"
let deploymentTargets: DeploymentTargets = .multiplatform(iOS: "27.0", macOS: "27.0")

/// Apple Developer team used for automatic code signing.
let developmentTeam = "S4J5D3N22R"

let project = Project(
    name: "Hermes",
    options: .options(
        automaticSchemesOptions: .disabled,
        disableBundleAccessors: true,
        disableSynthesizedResourceAccessors: true
    ),
    packages: [
        .local(path: "HermesKit"),
        .local(path: "HermesSpeech"),
    ],
    settings: .settings(
        base: [
            "SWIFT_VERSION": "6.0",
            "SWIFT_STRICT_CONCURRENCY": "complete",
            "SWIFT_UPCOMING_FEATURE_NONISOLATED_NONSENDING_BY_DEFAULT": "YES",
            "SWIFT_UPCOMING_FEATURE_INFER_ISOLATED_CONFORMANCES": "YES",
            "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
            // Build number (CFBundleVersion). CI previews override it with a
            // unique value per run, see .github/workflows/preview.yml.
            "CURRENT_PROJECT_VERSION": "1",
            // macOS: sandboxed app that only needs outgoing connections to the
            // Hermes instance. Ignored by the iOS SDK.
            "ENABLE_APP_SANDBOX": "YES",
            "ENABLE_OUTGOING_NETWORK_CONNECTIONS": "YES",
            // macOS: the microphone, for dictation. Ignored by the iOS SDK.
            "ENABLE_RESOURCE_ACCESS_AUDIO_INPUT": "YES",
            "ENABLE_HARDENED_RUNTIME": "YES",
        ].automaticCodeSigning(devTeam: developmentTeam)
    ),
    targets: [
        .target(
            name: "Hermes",
            destinations: [.iPhone, .iPad, .mac],
            product: .app,
            bundleId: bundleIdPrefix,
            deploymentTargets: deploymentTargets,
            infoPlist: .extendingDefault(with: [
                "CFBundleDisplayName": "Hermes",
                "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
                "UILaunchScreen": [:],
                // Required by App Store Connect for Mac apps (ITMS-90242).
                "LSApplicationCategoryType": "public.app-category.productivity",
                // Export compliance: only the system's encryption (HTTPS, Keychain), which is exempt.
                "ITSAppUsesNonExemptEncryption": false,
                "NSCameraUsageDescription": "Take a photo to send in a message.",
                "NSMicrophoneUsageDescription":
                    "Dictate messages to Hermes. Speech is transcribed on your device and never leaves it.",
                // Only the old SFSpeechRecognizer asks for it, but it costs nothing and avoids a crash if a
                // prompt ever appears.
                "NSSpeechRecognitionUsageDescription":
                    "Dictate messages to Hermes. Speech is transcribed on your device and never leaves it.",
                // `hermes://` links, opened by the widget (`AppLink` in HermesChat).
                "CFBundleURLTypes": [
                    [
                        "CFBundleURLName": "\(bundleIdPrefix)",
                        "CFBundleURLSchemes": ["hermes"],
                    ],
                ],
            ]),
            sources: ["App/Sources/**"],
            resources: ["App/Resources/**"],
            dependencies: [
                .package(product: "HermesAPI"),
                .package(product: "HermesSecurity"),
                .package(product: "HermesChat"),
                .package(product: "HermesVoice"),
                .package(product: "HermesSpeech"),
                .target(name: "HermesWidget"),
            ]
        ),
        .target(
            name: "HermesWidget",
            destinations: [.iPhone, .iPad, .mac],
            product: .appExtension,
            bundleId: "\(bundleIdPrefix).widget",
            deploymentTargets: deploymentTargets,
            infoPlist: .extendingDefault(with: [
                "CFBundleDisplayName": "Hermes",
                "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
                "NSExtension": [
                    "NSExtensionPointIdentifier": "com.apple.widgetkit-extension",
                ],
            ]),
            sources: ["Widget/Sources/**"],
            resources: ["Widget/Resources/**"],
            dependencies: [
                .package(product: "HermesChat"),
            ]
        ),
        .target(
            name: "HermesTests",
            destinations: [.iPhone, .iPad, .mac],
            product: .unitTests,
            bundleId: "\(bundleIdPrefix).tests",
            deploymentTargets: deploymentTargets,
            infoPlist: .default,
            sources: ["App/Tests/**"],
            dependencies: [
                .target(name: "Hermes")
            ]
        ),
    ],
    schemes: [
        .scheme(
            name: "Hermes",
            shared: true,
            buildAction: .buildAction(targets: ["Hermes"]),
            testAction: .targets(["HermesTests"]),
            runAction: .runAction(executable: "Hermes")
        )
    ]
)
