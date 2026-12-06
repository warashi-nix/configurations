import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


PROFILE = Path(__file__).parents[1] / "profile.sh"
WEB_SETTINGS = Path(__file__).parents[1] / "managed-settings-web.json"
DOCKERFILE = Path(os.environ.get("CHELLY_DOCKERFILE", Path(__file__).parents[2] / "Dockerfile"))
MANAGED = "/etc/claude-code/managed-settings.json"
WEB_TOOLS = ["WebFetch", "WebSearch"]

# 次の入口の代わりに、受け取った引数と mount の指定を記録する。
FAKE_NEXT = """#!/bin/sh
python3 -c 'import json, os, sys; json.dump({"args": sys.argv[1:], "mounts": os.environ.get("CHELLY_ADDITIONAL_MOUNTS"), "leaked": sorted(k for k in os.environ if k.startswith("CHELLY_PROFILE_"))}, open(os.environ["NEXT_LOG"], "w"))' "$@"
"""

BASE = "/nix:/nix:ro,claude-state:/home/warashi/.claude"


def image_managed_settings():
    lines = DOCKERFILE.read_text().splitlines()
    start = lines.index(f"COPY --chmod=0644 <<'EOF' {MANAGED}") + 1
    end = lines.index("EOF", start)
    return json.loads("\n".join(lines[start:end]))


class ProfileTest(unittest.TestCase):
    def setUp(self):
        test_tmp = Path(os.environ.get("TEST_TMPDIR", Path.cwd() / ".test-tmp"))
        test_tmp.mkdir(parents=True, exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(dir=test_tmp)
        self.root = Path(self.temporary.name)
        self.next = self.root / "next"
        self.next.write_text(FAKE_NEXT)
        self.next.chmod(0o755)
        self.log = self.root / "next.json"
        self.web = "/data/agent-config/managed-settings/web.json"
        self.env = {
            "PATH": os.environ["PATH"],
            "CHELLY_PROFILE_MOUNTS": BASE,
            "CHELLY_PROFILE_WEB_SETTINGS": self.web,
            "CHELLY_PROFILE_NEXT": str(self.next),
            "NEXT_LOG": str(self.log),
        }

    def tearDown(self):
        self.temporary.cleanup()

    def profile(self, *args, check=True):
        if self.log.exists():
            self.log.unlink()
        return subprocess.run(
            ["bash", str(PROFILE), *args], env=self.env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=check,
        )

    def launched(self):
        return json.loads(self.log.read_text()) if self.log.exists() else None

    def test_without_profile_the_image_settings_stay(self):
        # 既定の起動では image の managed settings が Web を止めたままにする。
        self.profile("run", "--", "claude")
        self.assertEqual(self.launched(), {"args": ["run", "--", "claude"], "mounts": None, "leaked": []})
        self.profile("--handoff", "fix", "run")
        self.assertEqual(self.launched(), {"args": ["--handoff", "fix", "run"], "mounts": None, "leaked": []})

    def test_web_profile_overlays_the_managed_settings_read_only(self):
        self.profile("--profile", "web", "run", "--", "claude")
        self.assertEqual(self.launched(), {
            "args": ["run", "--", "claude"],
            "mounts": f"{BASE},{self.web}:{MANAGED}:ro",
            "leaked": [],
        })

    def test_web_profile_passes_handoff_on(self):
        self.profile("--profile", "web", "--handoff", "fix", "run")
        self.assertEqual(self.launched()["args"], ["--handoff", "fix", "run"])
        self.assertEqual(self.launched()["mounts"], f"{BASE},{self.web}:{MANAGED}:ro")

    def test_unknown_profile_or_missing_command_does_not_start(self):
        for args in (("--profile", "nope", "run"), ("--profile",), ("--profile", "web"),
                     ("--profile", "web", "build")):
            result = self.profile(*args, check=False)
            self.assertNotEqual(result.returncode, 0, args)
            self.assertIsNone(self.launched(), args)

    def complete(self, *args, command="__complete"):
        result = self.profile(command, *args)
        self.assertIsNone(self.launched())
        lines = result.stdout.decode().splitlines()
        self.assertEqual(lines[-1], ":4")
        return lines[:-1]

    def test_completes_profile_names(self):
        self.assertEqual(self.complete("--profile", ""), ["web"])
        self.assertEqual(self.complete("--profile", "w", command="__completeNoDesc"), ["web"])
        self.assertEqual(self.complete("--profile", "x"), [])

    def test_completion_after_the_profile_goes_to_the_next_entrance(self):
        self.profile("__complete", "--profile", "web", "--handoff", "")
        self.assertEqual(self.launched()["args"], ["__complete", "--handoff", ""])
        self.profile("__completeNoDesc", "--profile", "web", "")
        self.assertEqual(self.launched()["args"], ["__completeNoDesc", ""])

    def test_web_settings_only_lift_the_web_denies_of_the_image(self):
        # 重ねたファイルが image の設定を置き換えるので、Web を許す以外の制限は image と揃える。
        image = image_managed_settings()
        self.assertEqual(sorted(set(WEB_TOOLS) & set(image["permissions"]["deny"])), WEB_TOOLS)
        image["permissions"]["deny"] = [t for t in image["permissions"]["deny"] if t not in WEB_TOOLS]
        self.assertEqual(json.loads(WEB_SETTINGS.read_text()), image)


if __name__ == "__main__":
    unittest.main()
