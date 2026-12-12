#!/usr/bin/env node
// Generate ios-spm/Package.swift for a release.
//
// Checksums come from the KEY=sha256 env files produced by
// build_spm_artifacts.sh (one file per platform), passed individually via
// --checksums and/or collected from a directory via --checksums-dir. Every
// release builds iOS, so its checksums are required: a missing one means a
// Release asset that was never uploaded, and SwiftPM eagerly downloads every
// binaryTarget in a resolved manifest, so that would break resolution for
// every consumer of the version. visionOS and tvOS are not built on every
// channel, so each one's product and targets are emitted only when all of its
// checksums are present; --require-visionos / --require-tvos true make them
// required as well.
import fs from "node:fs";
import path from "node:path";
import { parseArgs } from "node:util";

const USAGE = `Usage: node scripts/generate-spm-manifest.mjs --package <Package.swift> --version <version>
         (--checksums <file> ... | --checksums-dir <dir>)

  --package        path to the ios-spm Package.swift to (over)write
  --version        release version the manifest pins (nsVersion + asset URLs)
  --checksums      a checksums-<target>.env file from build_spm_artifacts.sh
                   (repeatable)
  --checksums-dir  directory to scan for checksums-*.env files (e.g. the merged
                   spm-artifacts download)
  --require-visionos  "true" fails unless every visionOS checksum is present;
                      empty or "false" emits visionOS only when they all are
  --require-tvos      "true" fails unless every tvOS checksum is present;
                      empty or "false" emits tvOS only when they all are
  -h, --help          show this help`;

let values;
try {
  ({ values } = parseArgs({
    options: {
      package: { type: "string" },
      version: { type: "string" },
      checksums: { type: "string", multiple: true, default: [] },
      "checksums-dir": { type: "string" },
      "require-visionos": { type: "string", default: "" },
      "require-tvos": { type: "string", default: "" },
      help: { type: "boolean", short: "h", default: false },
    },
  }));
} catch (e) {
  console.error(e.message);
  console.error(USAGE);
  process.exit(1);
}
if (values.help) {
  console.log(USAGE);
  process.exit(0);
}

const opts = {
  package: values.package,
  version: values.version,
  checksums: [...values.checksums],
};

const readFlag = (name) => {
  const input = values[name].trim();
  if (!["", "true", "false"].includes(input)) {
    console.error(`ERROR: --${name} must be "true" or "false", got "${input}"`);
    process.exit(1);
  }
  return input === "true";
};
const requireVisionos = readFlag("require-visionos");
const requireTvos = readFlag("require-tvos");

const checksumsDir = values["checksums-dir"];
if (checksumsDir) {
  if (!fs.existsSync(checksumsDir)) {
    console.error(`ERROR: --checksums-dir ${checksumsDir} does not exist`);
    process.exit(1);
  }
  const found = fs
    .readdirSync(checksumsDir)
    .filter((f) => /^checksums-.*\.env$/.test(f))
    .sort()
    .map((f) => path.join(checksumsDir, f));
  opts.checksums.push(...found);
}

if (!opts.package || !opts.version || opts.checksums.length === 0) {
  console.error(USAGE);
  process.exit(1);
}
console.log(`Using checksum files: ${opts.checksums.join(", ")}`);

// The version is interpolated into Swift source and into a release URL; accept
// semver (with optional prerelease) and nothing else.
const VERSION_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/;
if (!VERSION_RE.test(opts.version)) {
  console.error(`ERROR: "${opts.version}" is not a valid release version`);
  process.exit(1);
}

const REQUIRED_KEYS = [
  "NS_CHECKSUM_NATIVESCRIPT_IOS",
  "NS_CHECKSUM_TKLIVESYNC_IOS",
  "NS_CHECKSUM_LEAKPROBE_IOS",
  "NS_CHECKSUM_DEFAULTMETADATA_IOS",
];
const VISIONOS_KEYS = [
  "NS_CHECKSUM_NATIVESCRIPT_VISIONOS",
  "NS_CHECKSUM_TKLIVESYNC_VISIONOS",
  "NS_CHECKSUM_LEAKPROBE_VISIONOS",
];
const TVOS_KEYS = [
  "NS_CHECKSUM_NATIVESCRIPT_TVOS",
  "NS_CHECKSUM_TKLIVESYNC_TVOS",
  "NS_CHECKSUM_LEAKPROBE_TVOS",
];
const KNOWN_KEYS = new Set([...REQUIRED_KEYS, ...VISIONOS_KEYS, ...TVOS_KEYS]);

// A binaryTarget checksum must be a 64-char lowercase hex SHA-256. Reject
// anything else now (empty/truncated/uppercase) so we can't emit a manifest
// that resolves to a checksum mismatch later.
const SHA256_RE = /^[0-9a-f]{64}$/;
const checksums = {};
for (const file of opts.checksums) {
  const text = fs.readFileSync(file, "utf8");
  for (const line of text.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const eq = trimmed.indexOf("=");
    if (eq === -1) continue;
    const key = trimmed.slice(0, eq).trim();
    const value = trimmed.slice(eq + 1).trim();
    if (!key) continue;
    if (!KNOWN_KEYS.has(key)) {
      console.error(`ERROR: unknown checksum key ${key} in ${file}`);
      process.exit(1);
    }
    if (!SHA256_RE.test(value)) {
      console.error(
        `ERROR: ${key} in ${file} is not a valid SHA-256 checksum: "${value}"`
      );
      process.exit(1);
    }
    checksums[key] = value;
  }
}

const missing = REQUIRED_KEYS.filter((k) => !(k in checksums));
if (missing.length) {
  console.error(`ERROR: missing checksums: ${missing.join(", ")}`);
  process.exit(1);
}

// An optional platform is emitted whole or not at all.
const optionalPlatform = (label, keys, required) => {
  const present = keys.filter((k) => k in checksums);
  if (present.length && present.length !== keys.length) {
    const absent = keys.filter((k) => !(k in checksums));
    console.error(`ERROR: partial ${label} checksums, missing: ${absent.join(", ")}`);
    process.exit(1);
  }
  const included = present.length === keys.length;
  if (required && !included) {
    console.error(`ERROR: ${label} is in the release but its checksums are missing: ${keys.join(", ")}`);
    process.exit(1);
  }
  return included;
};
const includeVisionos = optionalPlatform("visionOS", VISIONOS_KEYS, requireVisionos);
const includeTvos = optionalPlatform("tvOS", TVOS_KEYS, requireTvos);

const visionosPlatform = includeVisionos
  ? `
        // XROS_DEPLOYMENT_TARGET of the frameworks; .v2 needs tools-version 6.0.
        .visionOS("2.0"),`
  : "";
const visionosProduct = includeVisionos
  ? `
        // visionOS family (xros + xrsimulator)
        .library(name: "NativeScriptVisionOS", targets: ["NativeScriptVisionOS", "TKLiveSyncVisionOS", "NativeScriptLeakProbeVisionOS"]),`
  : "";
const visionosTargets = includeVisionos
  ? `
        .binaryTarget(
            name: "NativeScriptVisionOS",
            url: "\\(releaseBase)/NativeScript.visionos.xcframework.zip",
            checksum: "${checksums.NS_CHECKSUM_NATIVESCRIPT_VISIONOS}"
        ),
        .binaryTarget(
            name: "TKLiveSyncVisionOS",
            url: "\\(releaseBase)/TKLiveSync.visionos.xcframework.zip",
            checksum: "${checksums.NS_CHECKSUM_TKLIVESYNC_VISIONOS}"
        ),
        .binaryTarget(
            name: "NativeScriptLeakProbeVisionOS",
            url: "\\(releaseBase)/NativeScriptLeakProbe.visionos.xcframework.zip",
            checksum: "${checksums.NS_CHECKSUM_LEAKPROBE_VISIONOS}"
        ),`
  : "";

const tvosPlatform = includeTvos
  ? `
        // TVOS_DEPLOYMENT_TARGET of the frameworks.
        .tvOS(.v15),`
  : "";
const tvosProduct = includeTvos
  ? `
        // tvOS family (appletvos + appletvsimulator)
        .library(name: "NativeScriptTvOS", targets: ["NativeScriptTvOS", "TKLiveSyncTvOS", "NativeScriptLeakProbeTvOS"]),`
  : "";
const tvosTargets = includeTvos
  ? `
        .binaryTarget(
            name: "NativeScriptTvOS",
            url: "\\(releaseBase)/NativeScript.tvos.xcframework.zip",
            checksum: "${checksums.NS_CHECKSUM_NATIVESCRIPT_TVOS}"
        ),
        .binaryTarget(
            name: "TKLiveSyncTvOS",
            url: "\\(releaseBase)/TKLiveSync.tvos.xcframework.zip",
            checksum: "${checksums.NS_CHECKSUM_TKLIVESYNC_TVOS}"
        ),
        .binaryTarget(
            name: "NativeScriptLeakProbeTvOS",
            url: "\\(releaseBase)/NativeScriptLeakProbe.tvos.xcframework.zip",
            checksum: "${checksums.NS_CHECKSUM_LEAKPROBE_TVOS}"
        ),`
  : "";

const manifest = `// swift-tools-version: 5.10
// The swift-tools-version declares the minimum version of Swift required to build this package.
//
// GENERATED FILE — DO NOT EDIT BY HAND.
// Emitted per release by scripts/generate-spm-manifest.mjs in
// github.com/NativeScript/ios. Every target points at an asset of the
// release's GitHub Release (SwiftPM eagerly downloads every binaryTarget in a
// resolved manifest, so a target without an uploaded asset would break
// resolution for every consumer of that version).
//
// Copyright OpenJS Foundation and other contributors, https://openjsf.org
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.

import PackageDescription

let nsVersion = "${opts.version}"
let releaseBase = "https://github.com/NativeScript/ios/releases/download/v\\(nsVersion)"

let package = Package(
    name: "NativeScriptSDK",
    platforms: [
        .iOS(.v15),
        .macCatalyst(.v15),${visionosPlatform}${tvosPlatform}
    ],
    products: [
        // iOS family (iphoneos + iphonesimulator + Mac Catalyst). Apps built by
        // the NativeScript CLI link their own metadata and use this product.
        .library(name: "NativeScript", targets: ["NativeScript", "TKLiveSync", "NativeScriptLeakProbe"]),
        // For embedding NativeScript into an existing app: also bundles default
        // iOS SDK metadata, used when the host provides none of its own.
        .library(name: "NativeScriptSDK", targets: ["NativeScript", "TKLiveSync", "NativeScriptLeakProbe", "NativeScriptDefaultMetadata"]),
${visionosProduct}${tvosProduct}
    ],
    dependencies: [],
    targets: [
        .binaryTarget(
            name: "NativeScript",
            url: "\\(releaseBase)/NativeScript.xcframework.zip",
            checksum: "${checksums.NS_CHECKSUM_NATIVESCRIPT_IOS}"
        ),
        .binaryTarget(
            name: "TKLiveSync",
            url: "\\(releaseBase)/TKLiveSync.xcframework.zip",
            checksum: "${checksums.NS_CHECKSUM_TKLIVESYNC_IOS}"
        ),
        .binaryTarget(
            name: "NativeScriptLeakProbe",
            url: "\\(releaseBase)/NativeScriptLeakProbe.xcframework.zip",
            checksum: "${checksums.NS_CHECKSUM_LEAKPROBE_IOS}"
        ),
        .binaryTarget(
            name: "NativeScriptDefaultMetadata",
            url: "\\(releaseBase)/NativeScriptDefaultMetadata.xcframework.zip",
            checksum: "${checksums.NS_CHECKSUM_DEFAULTMETADATA_IOS}"
        ),
${visionosTargets}${tvosTargets}
    ]
)
`;

fs.writeFileSync(opts.package, manifest);

console.log(`Generated ${opts.package}`);
console.log(`  version: ${opts.version}`);
console.log(
  `  targets: ${["iOS", includeVisionos && "visionOS", includeTvos && "tvOS"].filter(Boolean).join(" + ")}`
);
