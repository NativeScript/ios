// swift-tools-version: 5.10
// Local SwiftPM package embedded in @nativescript/visionos packages built with
// NS_SPM_MODE=embedded (the default outside the release pipeline). Product and
// target names mirror the visionOS half of the released
// github.com/NativeScript/ios-spm manifest (see generate-spm-manifest.mjs),
// but the binary targets point at the xcframework zips packed next to this
// manifest, so the npm package is fully self-contained and portable.
//
// The frameworks are zipped because npm strips symlinks; SwiftPM extracts
// local zip binary targets itself.
import PackageDescription

let package = Package(
    name: "NativeScriptSDK",
    platforms: [
        .iOS(.v15),
        .macCatalyst(.v15),
        // XROS_DEPLOYMENT_TARGET of the frameworks; .v2 needs tools-version 6.0.
        .visionOS("2.0"),
    ],
    products: [
        // visionOS family (xros + xrsimulator)
        .library(name: "NativeScriptVisionOS", targets: ["NativeScriptVisionOS", "TKLiveSyncVisionOS", "NativeScriptLeakProbeVisionOS"]),
    ],
    targets: [
        .binaryTarget(name: "NativeScriptVisionOS", path: "NativeScript.visionos.xcframework.zip"),
        .binaryTarget(name: "TKLiveSyncVisionOS", path: "TKLiveSync.visionos.xcframework.zip"),
        .binaryTarget(name: "NativeScriptLeakProbeVisionOS", path: "NativeScriptLeakProbe.visionos.xcframework.zip"),
    ]
)
