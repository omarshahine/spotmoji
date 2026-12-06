import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent


class WorkflowScriptTests(unittest.TestCase):
    def test_missing_packaged_image_names_resource(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "scripts").mkdir()
            shutil.copy(ROOT / "scripts/validate-app.sh", root / "scripts")
            resources = root / "Sources/Spotmoji/Resources"
            resources.mkdir(parents=True)
            (resources / "sample.jpg").touch()
            app = root / "Sample.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            binary = app / "Contents/MacOS/Spotmoji"
            binary.write_text("#!/bin/sh\necho 'Loaded 1 emoji records'\n")
            binary.chmod(0o755)
            commands = root / "bin"
            commands.mkdir()
            for command in ("plutil", "codesign"):
                stub = commands / command
                stub.write_text("#!/bin/sh\nexit 0\n")
                stub.chmod(0o755)
            result = subprocess.run(
                ["zsh", str(root / "scripts/validate-app.sh"), str(app)],
                env={**os.environ, "PATH": f"{commands}:{os.environ['PATH']}"},
                capture_output=True, text=True,
            )
            self.assertEqual(result.returncode, 1)
            self.assertIn("Packaged resource missing: sample.jpg", result.stderr)

    def test_discovery_pattern_survives_matching_root_file(self):
        line = next(line.strip()[5:] for line in
                    (ROOT / ".github/workflows/ci.yml").read_text().splitlines()
                    if "run: python3 -m unittest" in line)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "test_unrelated.py").touch()
            (root / "scripts").mkdir()
            (root / "scripts/test_expected.py").write_text(
                "import unittest\nclass Example(unittest.TestCase):\n"
                "    def test_example(self): self.assertTrue(True)\n")
            result = subprocess.run(["bash", "-c", line], cwd=root,
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Ran 1 test", result.stderr)

    def test_untracked_cask_reaches_safety_check(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        block = workflow.split("- name: Push Homebrew cask\n", 1)[1].split("\n      - name:", 1)[0]
        commands = block.split("run: |\n", 1)[1]
        commands = "\n".join(line[10:] for line in commands.splitlines())
        with tempfile.TemporaryDirectory() as directory:
            subprocess.run(["git", "init", "-q", "homebrew-tap"], cwd=directory, check=True)
            cask = Path(directory) / "homebrew-tap/Casks/spotmoji.rb"
            cask.parent.mkdir()
            cask.write_text('version "2.0.0"\n')
            release = Path(directory) / "release"
            release.mkdir()
            candidate = release / "spotmoji.rb"
            candidate.write_text(cask.read_text())
            commands_dir = Path(directory) / "bin"
            commands_dir.mkdir()
            recorder = commands_dir / "python3"
            recorder.write_text("#!/bin/sh\nprintf \"%s\\n\" \"$@\" > \"$CALL_LOG\"\n")
            recorder.chmod(0o755)
            call_log = Path(directory) / "call.log"
            result = subprocess.run(
                ["bash", "-c", commands], cwd=directory,
                env={**os.environ, "PATH": f"{commands_dir}:{os.environ['PATH']}",
                     "CALL_LOG": str(call_log), "VERSION": "2.0.0"},
                capture_output=True, text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(call_log.exists(), "Workflow did not invoke the safety check")
            self.assertEqual(call_log.read_text().splitlines(), [
                "scripts/release-safety.py", "push-cask", "homebrew-tap",
                "release/spotmoji.rb", "2.0.0",
            ])
            self.assertFalse(cask.exists(), "Untracked copy would block switching to remote main")
            self.assertEqual(candidate.read_text(), 'version "2.0.0"\n')
