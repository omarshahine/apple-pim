#!/usr/bin/env python3
"""Synthetic fixtures only. Run with python3 scripts/test/sweep-regressions.test.py."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(os.environ.get("PIM_SWEEP_TEST_ROOT", Path(__file__).resolve().parents[2]))
sys.dont_write_bytecode = True


class SweepTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="pim-sweep-")
        self.root = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def run_script(self, script, *args, env=None):
        return subprocess.run(["/bin/bash", str(ROOT / script), *map(str, args)],
                              env=env, capture_output=True, text=True)

    def fixture(self, path, text, executable=False):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
        if executable:
            target.chmod(0o755)
        return target

    def test_dependency_install_preserves_shipped_mcp_bundle(self):
        scripts = json.loads((ROOT / "mcp-server/package.json").read_text())["scripts"]
        self.fixture("package.json", json.dumps({"name": "synthetic-mcp", "version": "1.0.0", "private": True, "scripts": scripts}))
        bundle = self.fixture("dist/server.js", "shipped bundle")
        self.fixture("build.mjs", "import { writeFileSync } from \"node:fs\"; writeFileSync(\"dist/server.js\", \"rebuilt bundle\");")
        env = {**os.environ, "npm_config_cache": str(self.root / "cache")}
        install = subprocess.run(["npm", "install", "--offline", "--package-lock=false", "--no-audit", "--no-fund"], cwd=self.root, env=env, capture_output=True, timeout=30)
        self.assertEqual(install.returncode, 0, install.stderr)
        self.assertEqual(bundle.read_text(), "shipped bundle")
        build = subprocess.run(["npm", "run", "build"], cwd=self.root, env=env, capture_output=True, timeout=30)
        self.assertEqual(build.returncode, 0, build.stderr)
        self.assertEqual(bundle.read_text(), "rebuilt bundle")

    def test_verifier_rejects_unknown_and_trailing_options(self):
        for args in [(self.root, "--unknown"), (self.root, "--require-universal", "extra")]:
            result = self.run_script("scripts/verify-signed-clis.sh", *args)
            self.assertEqual(result.returncode, 2, result.stderr)

    def test_install_rejects_directory_and_symlink_before_replacing_any_cli(self):
        for symlink in [False, True]:
            source, dest = self.root / f"src-{symlink}", self.root / f"dest-{symlink}"
            source.mkdir()
            dest.mkdir()
            for name in ["calendar-cli", "reminder-cli", "contacts-cli", "mail-cli"]:
                (source / name).write_text("new")
                (dest / name).write_text("old")
            (dest / "mail-cli").unlink()
            if symlink:
                target = self.root / "directory"
                target.mkdir()
                (dest / "mail-cli").symlink_to(target)
            else:
                (dest / "mail-cli").mkdir()
            result = subprocess.run(["/bin/bash", "-c", 'source "$1"; pim_install_verified "$2" "$3"',
                                     "test", str(ROOT / "scripts/fetch-signed-clis.sh"), str(source), str(dest)],
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual((dest / "calendar-cli").read_text(), "old")

    def test_stage_rejects_empty_directory(self):
        result = self.run_script("scripts/build-helper-app.sh", "--stage", "")
        self.assertEqual(result.returncode, 2, result.stderr)

    def test_signed_install_does_not_invoke_python(self):
        source, dest = self.root / "source", self.root / "destination"
        source.mkdir()
        for name in ["calendar-cli", "reminder-cli", "contacts-cli", "mail-cli"]:
            (source / name).write_text("synthetic binary")
        self.fixture("bin/python3", '#!/bin/sh\necho invoked > "$PYTHON_MARKER"\nexit 97\n', True)
        marker = self.root / "python-invoked"
        env = {**os.environ, "PATH": str(self.root / "bin") + os.pathsep + os.environ["PATH"], "PYTHON_MARKER": str(marker)}
        result = subprocess.run(["bash", "-c", 'source "$1"; pim_install_verified "$2" "$3"', "test",
                                 str(ROOT / "scripts/fetch-signed-clis.sh"), str(source), str(dest)], env=env, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(marker.exists())

    def make_bump_fixture(self):
        for name in ["bump-version.sh", "check-versions.sh"]:
            target = self.root / "scripts" / name
            target.parent.mkdir(exist_ok=True)
            shutil.copy2(ROOT / "scripts" / name, target)
        for name in [".claude-plugin/plugin.json", "mcp-server/package.json", "openclaw/package.json", "openclaw/openclaw.plugin.json"]:
            self.fixture(name, json.dumps({"version": "1.0.0"}))
        self.fixture(".claude-plugin/marketplace.json", json.dumps({"plugins": [{"version": "1.0.0"}]}))
        self.fixture("mcp-server/node_modules/.bin/esbuild", "#!/bin/sh\nexit 0\n", True)
        for dep in ["mailparser", "turndown"]:
            (self.root / "node_modules" / dep).mkdir(parents=True)
        self.fixture("bin/npm", '#!/bin/sh\nprintf broken > dist/server.js\n', True)
        # Test cleanup uses an isolated directory, without a desktop Trash dependency.
        self.fixture("bin/trash", '#!/bin/sh\npython3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$1"\n', True)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        return {**os.environ, "PATH": str(self.root / "bin") + os.pathsep + os.environ["PATH"]}

    def test_failed_bump_restores_bundle_and_manifests(self):
        env = self.make_bump_fixture()
        bundle = self.fixture("mcp-server/dist/server.js", 'name: "apple-pim-mcp",\nversion: "1.0.0",\n')
        old = bundle.read_bytes()
        result = subprocess.run(["bash", str(self.root / "scripts/bump-version.sh"), "2.0.0"], env=env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(bundle.read_bytes(), old)
        self.assertEqual(json.loads((self.root / "mcp-server/package.json").read_text())["version"], "1.0.0")
        self.assertFalse((self.root / ".git/apple-pim-version.lock").exists())

    def test_bump_rejects_concurrent_transaction(self):
        env = self.make_bump_fixture()
        (self.root / ".git/apple-pim-version.lock").mkdir()
        result = subprocess.run(["bash", str(self.root / "scripts/bump-version.sh"), "2.0.0"], env=env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"checkout lock", result.stderr)

    def test_cleanup_failure_releases_lock_and_retains_recovery_files(self):
        env = self.make_bump_fixture()
        self.fixture("bin/trash", "#!/bin/sh\nexit 1\n", True)
        self.fixture("mcp-server/dist/server.js", 'name: "apple-pim-mcp",\nversion: "1.0.0",\n')
        result = subprocess.run(["bash", str(self.root / "scripts/bump-version.sh"), "2.0.0"], env=env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / ".git/apple-pim-version.lock").exists())
        self.assertTrue(list((self.root / ".git/apple-pim-version-recovery").glob("*/server.js")))

    def test_absent_bundle_rolls_back_without_trash(self):
        env = self.make_bump_fixture()
        self.fixture("bin/trash", "#!/bin/sh\nexit 127\n", True)
        (self.root / "mcp-server/dist").mkdir()
        result = subprocess.run(["bash", str(self.root / "scripts/bump-version.sh"), "2.0.0"], env=env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "mcp-server/dist/server.js").exists())
        self.assertFalse((self.root / ".git/apple-pim-version.lock").exists())

    def test_successful_bump_stays_successful_when_trash_fails(self):
        env = self.make_bump_fixture()
        self.fixture("bin/trash", "#!/bin/sh\nexit 1\n", True)
        self.fixture("mcp-server/dist/server.js", 'name: "apple-pim-mcp",\nversion: "1.0.0",\n')
        self.fixture("bin/npm", '#!/bin/sh\nprintf \'name: "apple-pim-mcp",\\nversion: "2.0.0",\\n\' > dist/server.js\n', True)
        result = subprocess.run(["bash", str(self.root / "scripts/bump-version.sh"), "2.0.0"], env=env, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / ".git/apple-pim-version.lock").exists())
        self.assertFalse((self.root / ".git/apple-pim-version-recovery").exists())

    def test_successful_build_reports_lock_release_failure(self):
        env = self.make_bump_fixture()
        self.fixture("mcp-server/dist/server.js", 'name: "apple-pim-mcp",\nversion: "1.0.0",\n')
        self.fixture("bin/npm", '#!/bin/sh\nprintf \'name: "apple-pim-mcp",\\nversion: "2.0.0",\\n\' > dist/server.js\n', True)
        self.fixture("bin/rmdir", "#!/bin/sh\nexit 1\n", True)
        result = subprocess.run(["bash", str(self.root / "scripts/bump-version.sh"), "2.0.0"], env=env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue((self.root / ".git/apple-pim-version.lock").exists())
        self.assertEqual(json.loads((self.root / "mcp-server/package.json").read_text())["version"], "2.0.0")

    def test_version_check_preserves_whitespace(self):
        self.make_bump_fixture()
        self.fixture("mcp-server/dist/server.js", 'name: "apple-pim-mcp",\nversion: "1.0.0",\n')
        self.fixture("openclaw/package.json", json.dumps({"version": "1.0.0 1.0.0"}))
        result = subprocess.run(["bash", str(self.root / "scripts/check-versions.sh")], capture_output=True)
        self.assertNotEqual(result.returncode, 0)

    def test_formula_updates_paired_source_and_keeps_nested_checksums(self):
        spec = importlib.util.spec_from_file_location("formula", ROOT / "scripts/update-tap-formula.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        nested = "a" * 64
        old = 'class Synthetic < Formula\n  on_macos do\n    sha256 "' + nested + '"\n  end\n  url "https://example.com/apple-pim-clis-1.0.0-universal.zip"\n  sha256 "' + "b" * 64 + '"\nend\n'
        result = module.update(old, "https://example.com/new.zip", "c" * 64, "2.0.0")
        self.assertIn('    sha256 "' + nested + '"', result)
        self.assertIn('  url "https://example.com/new.zip"\n  sha256 "' + "c" * 64 + '"', result)
        self.assertEqual(module.update(old, "https://example.com/older.zip", "c" * 64, "0.9.0"), old)
        with self.assertRaises(ValueError):
            module.update(old.replace('  sha256 "' + "b" * 64 + '"', ''), "https://example.com/new.zip", "c" * 64, "2.0.0")


if __name__ == "__main__":
    unittest.main()
