#!/usr/bin/env python3
"""generate-spm-manifest.mjs requires iOS and visionOS, and emits tvOS whole or not at all.

Runs the generator with synthetic checksum files the way the release
workflow does (--checksums-dir over the merged spm-artifacts download).
"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
GENERATOR = ROOT / 'scripts/generate-spm-manifest.mjs'
KEYS = {
    'ios': [
        'NS_CHECKSUM_NATIVESCRIPT_IOS',
        'NS_CHECKSUM_TKLIVESYNC_IOS',
        'NS_CHECKSUM_LEAKPROBE_IOS',
        'NS_CHECKSUM_DEFAULTMETADATA_IOS',
    ],
    'visionos': [
        'NS_CHECKSUM_NATIVESCRIPT_VISIONOS',
        'NS_CHECKSUM_TKLIVESYNC_VISIONOS',
        'NS_CHECKSUM_LEAKPROBE_VISIONOS',
    ],
    'tvos': [
        'NS_CHECKSUM_NATIVESCRIPT_TVOS',
        'NS_CHECKSUM_TKLIVESYNC_TVOS',
        'NS_CHECKSUM_LEAKPROBE_TVOS',
    ],
}
TVOS_FRAGMENTS = [
    '.tvOS(.v15),',
    '.library(name: "NativeScriptTvOS", targets: ["NativeScriptTvOS", "TKLiveSyncTvOS", "NativeScriptLeakProbeTvOS"])',
    'name: "NativeScriptTvOS",\n            url: "\\(releaseBase)/NativeScript.tvos.xcframework.zip"',
    'name: "TKLiveSyncTvOS",\n            url: "\\(releaseBase)/TKLiveSync.tvos.xcframework.zip"',
    'name: "NativeScriptLeakProbeTvOS",\n            url: "\\(releaseBase)/NativeScriptLeakProbe.tvos.xcframework.zip"',
]
VISION_FRAGMENTS = ['.visionOS("2.0"),', '.library(name: "NativeScriptVisionOS"', 'NativeScript.visionos.xcframework.zip']


def checksum(key):
    return format(abs(hash(key)) % (1 << 64), '016x') * 4


class Manifest(unittest.TestCase):
    def generate(self, platforms, keys=None, extra=()):
        with tempfile.TemporaryDirectory() as tmp:
            checksums = Path(tmp) / 'spm-artifacts'
            checksums.mkdir()
            for platform in platforms:
                lines = [f'{k}={checksum(k)}' for k in (keys or KEYS)[platform]]
                (checksums / f'checksums-{platform}.env').write_text('\n'.join(lines) + '\n')
            manifest = Path(tmp) / 'Package.swift'
            result = subprocess.run(
                ['node', GENERATOR, '--package', manifest, '--version', '9.9.9', '--checksums-dir', checksums, *extra],
                capture_output=True, text=True)
            return result, manifest.read_text() if manifest.exists() else ''

    def test_release_with_tvos_carries_every_platform(self):
        result, manifest = self.generate(['ios', 'visionos', 'tvos'])
        self.assertEqual(result.returncode, 0, result.stderr)
        for fragment in TVOS_FRAGMENTS + VISION_FRAGMENTS:
            self.assertIn(fragment, manifest)
        for key in KEYS['tvos']:
            self.assertIn(checksum(key), manifest)
        self.assertIn('let nsVersion = "9.9.9"', manifest)
        self.dump_package(manifest)

    def test_release_without_tvos_omits_tvos(self):
        result, manifest = self.generate(['ios', 'visionos'])
        self.assertEqual(result.returncode, 0, result.stderr)
        for fragment in VISION_FRAGMENTS:
            self.assertIn(fragment, manifest)
        for key in KEYS['ios'] + KEYS['visionos']:
            self.assertIn(checksum(key), manifest)
        self.assertNotIn('tvOS', manifest)
        self.assertNotIn('.tvos.', manifest)
        self.dump_package(manifest)

    def test_required_tvos_is_emitted(self):
        result, manifest = self.generate(['ios', 'visionos', 'tvos'], extra=['--require-tvos', 'true'])
        self.assertEqual(result.returncode, 0, result.stderr)
        for fragment in TVOS_FRAGMENTS:
            self.assertIn(fragment, manifest)

    def test_required_tvos_missing_is_rejected(self):
        result, manifest = self.generate(['ios', 'visionos'], extra=['--require-tvos', 'true'])
        self.assertEqual(result.returncode, 1)
        self.assertIn('NS_CHECKSUM_NATIVESCRIPT_TVOS', result.stderr)
        self.assertEqual(manifest, '')

    def test_require_tvos_false_allows_missing_tvos(self):
        result, manifest = self.generate(['ios', 'visionos'], extra=['--require-tvos', 'false'])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('tvOS', manifest)

    def test_invalid_require_tvos_is_rejected(self):
        result, _ = self.generate(['ios', 'visionos', 'tvos'], extra=['--require-tvos', 'yes'])
        self.assertEqual(result.returncode, 1)
        self.assertIn('--require-tvos', result.stderr)

    def test_missing_ios_or_visionos_is_rejected(self):
        for platform, key in (('ios', 'NS_CHECKSUM_DEFAULTMETADATA_IOS'), ('visionos', 'NS_CHECKSUM_LEAKPROBE_VISIONOS')):
            with self.subTest(platform=platform):
                keys = dict(KEYS, **{platform: [k for k in KEYS[platform] if k != key]})
                result, _ = self.generate(['ios', 'visionos', 'tvos'], keys=keys)
                self.assertEqual(result.returncode, 1)
                self.assertIn(key, result.stderr)

    def test_partial_tvos_is_rejected(self):
        partial = dict(KEYS, tvos=KEYS['tvos'][:1])
        result, _ = self.generate(['ios', 'visionos', 'tvos'], keys=partial)
        self.assertEqual(result.returncode, 1)
        self.assertIn('NS_CHECKSUM_LEAKPROBE_TVOS', result.stderr)

    def dump_package(self, manifest):
        """The emitted Swift must load as a package manifest, not merely look like one."""
        if 'CI' not in os.environ and not os.environ.get('SPM_DUMP_PACKAGE'):
            return
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / 'Package.swift').write_text(manifest)
            subprocess.run(['swift', 'package', 'dump-package', '--package-path', tmp], check=True, capture_output=True)


if __name__ == '__main__':
    unittest.main()
