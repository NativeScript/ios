#!/usr/bin/env python3
"""resolve-release.mjs: version, npm dist-tag and build matrix per trigger."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
RESOLVER = ROOT / 'scripts/resolve-release.mjs'
PACKAGE_VERSION = json.loads((ROOT / 'package.json').read_text())['version']


def resolve(ref, *args):
    with tempfile.NamedTemporaryFile('r', suffix='.env') as out:
        # Pull request CI exports NPM_TAG=pr and NPM_VERSION, which the version scripts read.
        env = {k: v for k, v in os.environ.items() if not k.startswith(('GITHUB_', 'NPM_')) and k != 'LAST_TAGGED_VERSION'}
        env.update(GITHUB_REF=ref, GITHUB_OUTPUT=out.name)
        result = subprocess.run(['node', RESOLVER, *args], env=env, capture_output=True, text=True)
        if result.returncode:
            return result, None
        values = dict(line.split('=', 1) for line in out.read().splitlines())
        values['targets'] = [e['target'] for e in json.loads(values['BUILD_MATRIX'])['include']]
        return result, values


class Resolve(unittest.TestCase):
    def check(self, ref, args, tag, targets):
        result, values = resolve(ref, *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(values['NPM_TAG'], tag)
        self.assertEqual(values['targets'], targets)
        self.assertEqual(values['INCLUDE_TVOS'], 'true' if 'tvos' in targets else 'false')
        return values

    def test_push_to_main_is_next_without_tvos(self):
        values = self.check('refs/heads/main', ['--version', '', '--include-tvos', 'false'], 'next', ['ios', 'visionos'])
        self.assertIn('-next.', values['NPM_VERSION'])

    def test_version_tag_is_latest_with_tvos(self):
        values = self.check(f'refs/tags/v{PACKAGE_VERSION}', ['--include-tvos', 'false'], 'latest', ['tvos', 'ios', 'visionos'])
        self.assertEqual(values['NPM_VERSION'], PACKAGE_VERSION)

    def test_dispatch_next_version_leaves_out_tvos(self):
        values = self.check('refs/heads/main', ['--version', '9.2.0-next.0', '--include-tvos', 'false'], 'next', ['ios', 'visionos'])
        self.assertEqual(values['NPM_VERSION'], '9.2.0-next.0')

    def test_dispatch_next_version_with_include_tvos(self):
        values = self.check('refs/heads/feat/x', ['--version', 'v9.2.0-next.0', '--include-tvos', 'true'], 'next', ['tvos', 'ios', 'visionos'])
        self.assertEqual(values['NPM_VERSION'], '9.2.0-next.0')

    def test_dispatch_release_version_includes_tvos(self):
        self.check('refs/heads/main', ['--version', '9.2.0', '--include-tvos', 'false'], 'latest', ['tvos', 'ios', 'visionos'])
        self.check('refs/heads/main', ['--version', '9.2.0-rc.0'], 'rc', ['tvos', 'ios', 'visionos'])

    def test_invalid_include_tvos_is_rejected(self):
        result, _ = resolve('refs/heads/main', '--version', '9.2.0-next.0', '--include-tvos', 'yes')
        self.assertEqual(result.returncode, 1)
        self.assertIn('--include-tvos', result.stderr)


if __name__ == '__main__':
    unittest.main()
