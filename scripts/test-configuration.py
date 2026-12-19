#!/usr/bin/env python3
"""Configuration checks using synthetic projects and mocked Xcode discovery."""
import os
import json
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parent.parent


class ConfigurationTests(unittest.TestCase):
    def test_ui_scheme_builds_an_isolated_fixture_capable_target(self):
        project = json.loads(subprocess.check_output(['ruby', '-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.load_file(ARGV.fetch(0)))', str(ROOT / 'project.yml')], text=True))
        scheme = project['schemes']['ShellCraftUITests']
        configuration = scheme['test']['config']
        self.assertEqual(project['configs'][configuration], 'debug')
        app = project['targets']['ShellCraft']['settings']
        self.assertNotEqual(app['configs'][configuration]['PRODUCT_BUNDLE_IDENTIFIER'], app['base']['PRODUCT_BUNDLE_IDENTIFIER'])
        self.assertEqual(scheme['test']['targets'], ['ShellCraftUITests'])
        self.assertEqual(project['schemes']['ShellCraft']['test']['targets'], ['ShellCraftTests'])

    def test_local_version_prompt_reads_quoted_build_number(self):
        source = (ROOT / 'release.sh').read_text()
        function = source[source.index('prompt_version() {'):source.index('update_version() {')]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'scripts').mkdir()
            (root / 'scripts/read-build-number.rb').write_bytes((ROOT / 'scripts/read-build-number.rb').read_bytes())
            (root / 'project.yml').write_text('targets:\n  ShellCraft:\n    settings:\n      base:\n        MARKETING_VERSION: "1.0"\n        CURRENT_PROJECT_VERSION: "042" # build\n')
            setup = 'set -euo pipefail\nPROJECT_YML=project.yml\nBUMP_TYPE=patch\nDRY_RUN=true\nBOLD=\nNC=\ninfo() { echo "$1"; }\nsuccess() { echo "$1"; }\nerror() { echo "$1"; }\nheader() { :; }\n'
            result = subprocess.run(['bash', '-c', setup + function + '\nprompt_version\n'], cwd=root, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('build 43', result.stdout)

    def test_release_workflow_outputs_unquoted_build_scalar(self):
        workflow = (ROOT / '.github/workflows/release.yml').read_text()
        step = re.search(r'- name: Resolve version from tag\n.*?run: \|\n(.*?)(?=\n      # Select the Xcode)', workflow, re.S)
        self.assertIsNotNone(step)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'scripts').mkdir()
            (root / 'scripts/read-build-number.rb').write_bytes((ROOT / 'scripts/read-build-number.rb').read_bytes())
            (root / 'project.yml').write_text('targets:\n  ShellCraft:\n    settings:\n      base:\n        MARKETING_VERSION: "1"\n        CURRENT_PROJECT_VERSION: "42" # build\n')
            output = root / 'output'
            env = dict(os.environ, GITHUB_REF_NAME='v1', GITHUB_OUTPUT=str(output))
            result = subprocess.run(['bash', '-eo', 'pipefail', '-c', textwrap.dedent(step.group(1))], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(output.read_text().splitlines(), ['version=1', 'build=42'])

    def test_notarization_checks_each_required_secret_before_packaging(self):
        workflow = (ROOT / '.github/workflows/release.yml').read_text()
        step = re.search(r'- name: Notarize and staple\n.*?run: \|\n(.*?)(?=\n      - name: Package)', workflow, re.S)
        self.assertIsNotNone(step)
        secrets = {
            'ASC_KEY_ID': 'APP_STORE_CONNECT_API_KEY_ID',
            'ASC_ISSUER_ID': 'APP_STORE_CONNECT_API_ISSUER_ID',
            'ASC_PRIVATE_KEY': 'APP_STORE_CONNECT_API_PRIVATE_KEY',
        }
        # Intercept packaging so the workflow cannot reach notarization.
        command = 'ditto() { printf packaged; exit 0; }\n' + textwrap.dedent(step.group(1))
        for variable, name in secrets.items():
            with self.subTest(missing=name):
                env = dict.fromkeys(secrets, 'synthetic')
                env[variable] = ''
                result = subprocess.run(['/bin/bash', '-ec', command], env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f'Missing {name}', result.stderr)
                self.assertEqual(result.stdout, '')
        result = subprocess.run(['/bin/bash', '-ec', command], env=dict.fromkeys(secrets, 'synthetic'),
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, 'packaged')

    def test_build_number_scalar(self):
        for value, expected in [('2', '2'), ('"42" # build', '42'), ('"1.2.3"', '1.2.3'), ('1.20', '1.20')]:
            with self.subTest(value=value), tempfile.TemporaryDirectory() as directory:
                project = Path(directory) / 'project.yml'
                project.write_text('targets:\n  ShellCraft:\n    settings:\n      base:\n        CURRENT_PROJECT_VERSION: ' + value + '\n')
                result = subprocess.run(['ruby', str(ROOT / 'scripts/read-build-number.rb'), str(project)], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), expected)

    def test_build_number_rejects_invalid_scalars(self):
        for value in ['null', 'true', '""', '"2\\nforged=1"', '"1.2.3.4"', '[2]', '"v2"']:
            with self.subTest(value=value), tempfile.TemporaryDirectory() as directory:
                project = Path(directory) / 'project.yml'
                project.write_text('targets:\n  ShellCraft:\n    settings:\n      base:\n        CURRENT_PROJECT_VERSION: ' + value + '\n')
                result = subprocess.run(['ruby', str(ROOT / 'scripts/read-build-number.rb'), str(project)], capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, '')

    def test_discovery_when_xcode_select_is_unset(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            script_dir = root / 'scripts'
            script_dir.mkdir()
            developer = root / 'Applications/Xcode.app/Contents/Developer'
            developer.mkdir(parents=True)
            (developer.parent / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleShortVersionString': '27.2'}))
            select = root / 'xcode-select'
            select.write_text('#!/bin/bash\nexit 1\n')
            select.chmod(0o755)
            source = (ROOT / 'scripts/finalize-project.sh').read_text().replace('/usr/bin/xcode-select', str(select)).replace('/Applications/Xcode*.app', str(root / 'Applications/Xcode*.app'))
            script = script_dir / 'finalize-project.sh'
            script.write_text(source)
            env = {key: value for key, value in os.environ.items() if key not in ['DEVELOPER_DIR', 'XCODE_PROJECT_CONVERTER_DIR']}
            result = subprocess.run(['bash', str(script), '--check'], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            env['XCODE_PROJECT_CONVERTER_DIR'] = str(root / 'missing')
            result = subprocess.run(['bash', str(script), '--check'], env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0, 'An explicit invalid override must not discover another converter')


if __name__ == '__main__':
    unittest.main()
