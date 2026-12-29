"""Check GNOME login selection in the wizard and offline desktop actions."""
from pathlib import Path
import subprocess
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[1]
CONFIGS = sorted((ROOT / "blueprints").glob("*/configure.toml"))


class LoginSelection(unittest.TestCase):
    def test_wizard(self):
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "gnome-login"
            src = ROOT / "base/peacock-oobe"
            subprocess.run(["cc", "-std=gnu11", "-ffunction-sections", "-Wl,--gc-sections",
                            "-I", src, ROOT / "tests/gnome-login.c", src / "blueprint.c",
                            src / "toml.c", "-o", exe], check=True)
            subprocess.run([exe, *CONFIGS], cwd=ROOT, check=True)

    def test_saved_answers(self):
        catalog = tomllib.loads((ROOT / "blueprints/catalog/desktops.toml").read_text())
        gdm = next(login for login in catalog["login"] if login["id"] == "gdm")
        for config in CONFIGS:
            flavor = config.parent.name
            script = config.with_name("desktop.sh").read_text()
            # Run the selection block only, without mounting or installing anything.
            start = script.index('case "${BP_DESKTOP_ID:-}:${BP_DM_ID:-}"')
            block = script[start:script.index("\n\n", start)]
            deb = flavor in ("debian", "kali")
            for desktop in ("gnome", "gnome-mobile", "phosh", "plasma-mobile", "kde-plasma"):
                for saved in [None, *catalog["login"]]:
                    login = saved or {}
                    with self.subTest(flavor=flavor, desktop=desktop, saved=login.get("id")):
                        def values(entry):
                            service = entry.get("service", {})
                            binary = entry.get("binary", {})
                            return [" ".join(entry.get("packages", {}).get(flavor, [])),
                                    service.get(flavor, service.get("default", "")),
                                    binary.get(flavor, binary.get("default", "")) if deb else ""]
                        packages, service, binary = values(login)
                        env = dict(BP_DESKTOP_ID=desktop, BP_DM_ID=login.get("id", ""),
                                   BP_DM_PACKAGES=packages, BP_DM_SERVICE=service, BP_DM_BINARY=binary)
                        command = block + '\n printf "%s\\n" "$dm_pkg" "$dm_svc" "${dm_bin:-}"'
                        result = subprocess.check_output(["/bin/sh", "-eu", "-c", command],
                                                         env=env, text=True)
                        expected = gdm if desktop in ("gnome", "gnome-mobile") else login
                        self.assertEqual(result.splitlines(), values(expected))


if __name__ == "__main__":
    unittest.main()
