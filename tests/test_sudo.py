"""Check every signed flavor's mandatory admin policy."""
import re
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "blueprints"


class SudoPolicies(unittest.TestCase):
    def test_policies(self):
        index = tomllib.loads((ROOT / "index.toml").read_text())
        for entry in index["flavor"]:
            flavor = entry["id"]
            group = "sudo" if flavor in ("debian", "kali") else "wheel"
            with self.subTest(flavor=flavor), tempfile.TemporaryDirectory() as tmp:
                folder = ROOT / flavor
                config = tomllib.loads((folder / "configure.toml").read_text())
                stage = "desktop" if flavor == "arch" else "account"
                action = next(s for s in config["stage"] if s["id"] == stage)
                self.assertFalse(action.get("when"))
                account = (folder / "account.sh").read_text()
                self.assertIn(f"{group},peacock-admin", account)
                script = (folder / action["script"]).read_text()
                self.assertNotIn("NOPASSWD", script)
                if flavor == "alpine":
                    for stage in (script, (folder / "prep-base.sh").read_text()):
                        self.assertIn("doas doas-sudo-shim", stage)
                    self.assertIn('echo "permit persist :wheel"', script)
                    self.assertNotIn("nopass", script)
                    self.assertLess(script.index('doas -C "$tmp"'), script.index('mv -f "$tmp" "$policy"'))
                    continue
                # Extract the actual printf argument and parse it in isolation.
                match = re.search(r'printf "%s\\n" "([^"]+)" > "\$tmp"', script)
                self.assertIsNotNone(match)
                policy = match[1]
                self.assertIn(f"%{group} ALL=(ALL:ALL) PASSWD: ALL", policy.splitlines())
                if flavor == "opensuse":
                    self.assertIn("Defaults:%wheel !targetpw", policy.splitlines())
                path = Path(tmp) / "policy"
                path.write_text(policy + "\n")
                path.chmod(0o440)
                subprocess.run(["visudo", "-cqf", str(path)], check=True)
                self.assertLess(script.index('visudo -cf "$tmp"'), script.index('mv -f "$tmp" "$policy"'))


if __name__ == "__main__":
    unittest.main()
