"""Exercise the signed package actions without running any package manager."""
from pathlib import Path
import re
import subprocess
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[1] / "blueprints"
MANAGERS = dict(arch="pacman", alpine="apk", debian="apt-get", kali="apt-get",
                fedora="dnf", opensuse="zypper", void="xbps-install")
MOCK = """
bp_progress() { :; }
bp_log() { :; }
bp_fail() { exit 1; }
run_in_target() { echo "$*"; return "$FAIL"; }
. "$SCRIPT"
"""


def stage(flavor):
    config = tomllib.loads((ROOT / flavor / "configure.toml").read_text())
    return next(s for s in config["stage"] if s["id"] == "packages")


def simulate(flavor, desktop="plasma-mobile", fail=False, **answers):
    with tempfile.TemporaryDirectory() as root:
        # Simulate existing procfs and service policy. Never mount the host.
        for name in ("proc/self", "usr/sbin/policy-rc.d"):
            path = Path(root, name)
            path.parent.mkdir(parents=True)
            path.touch()
        env = dict(ROOT="/" if flavor == "arch" else root, PATH="/nonexistent", BP_DESKTOP_ID=desktop,
                   SCRIPT=str(ROOT / flavor / stage(flavor)["script"]), FAIL=str(int(fail)))
        env.update({"ANS_pkg_" + key: value for key, value in answers.items()})
        result = subprocess.run(["/bin/sh", "-c", MOCK], env=env, capture_output=True, text=True)
        if result.returncode != int(fail):
            raise AssertionError(result)
        return result.stdout.split()


class Selection(unittest.TestCase):
    def test_plasma_icons_are_required(self):
        catalog = tomllib.loads((ROOT / "catalog/desktops.toml").read_text())
        packages = {d["id"]: d["packages"] for d in catalog["desktop"]}
        required = {"breeze-icon-theme", "hicolor-icon-theme",
                    "qt6-svg-plugins", "libkf6iconthemes-bin"}
        for desktop in ("plasma-mobile", "kde-plasma"):
            for flavor in ("kali", "debian"):
                with self.subTest(desktop=desktop, flavor=flavor):
                    self.assertFalse(required.difference(packages[desktop][flavor]))

    def test_all_flavors(self):
        index = tomllib.loads((ROOT / "index.toml").read_text())
        self.assertEqual({f["id"] for f in index["flavor"]}, set(MANAGERS))
        for flavor, manager in MANAGERS.items():
            with self.subTest(flavor=flavor):
                fields = stage(flavor)["field"]
                self.assertTrue(all(f["type"] == "toggle" for f in fields))
                defaults = {f["key"].removeprefix("pkg_"): f["default"] for f in fields}
                args = simulate(flavor, **defaults)
                self.assertIn(manager, args)
                self.assertIn("dolphin", args)
                self.assertNotIn("git", args)
                self.assertFalse(simulate(flavor, **dict.fromkeys(defaults, "false")))
                self.assertFalse(simulate(flavor, terminal="true --bad-option"))
                self.assertFalse(simulate(flavor, desktop="", **defaults))
                self.assertIn("git", simulate(flavor, desktop="", devtools="true"))
                for f in fields:
                    if f["key"] in ("pkg_terminal", "pkg_files", "pkg_browser", "pkg_editor"):
                        self.assertEqual(f["when"], "desktop != none")
                for key in defaults:
                    desktop = "phosh" if key == "sms" else "plasma-mobile"
                    self.assertIn(manager, simulate(flavor, desktop=desktop, **{key: "true"}))
                simulate(flavor, terminal="true", fail=True)

    def test_groups_on_every_desktop(self):
        catalog = tomllib.loads((ROOT / "catalog/desktops.toml").read_text())
        for flavor in MANAGERS:
            fields = {f["key"][4:]: f for f in stage(flavor)["field"]}
            defaults = {key: f["default"] for key, f in fields.items()}
            for desktop in catalog["desktop"]:
                session = desktop["id"]
                with self.subTest(flavor=flavor, desktop=session):
                    kde = session in ("kde-plasma", "plasma-mobile")
                    expected = dict(mobile="kamoso", utilities="kclock", media="haruna",
                                    office="okular", tools="spectacle", maps="kweather") if kde else dict(
                        mobile="gnome-contacts", utilities="gnome-clocks", media="totem",
                        office="papers", tools="gnome-system-monitor", maps="gnome-maps")
                    apps = simulate(flavor, desktop=session, **defaults)
                    self.assertNotIn("wallpaper", fields)
                    bundled = [pkg for pkg in desktop["native"][flavor]
                               if pkg.startswith("peacock-wallpapers-")]
                    self.assertEqual(bundled, ["peacock-wallpapers-" + flavor])
                    self.assertFalse(set(bundled).intersection(apps))
                    if session in ("phosh", "gnome", "gnome-mobile"):
                        self.assertTrue({"gnome-console", "nautilus"} <= set(apps))
                        self.assertNotIn("dolphin", apps)
                    for key, app in expected.items():
                        self.assertEqual(fields[key]["when"], "desktop != none")
                        enabled = key in ("mobile", "utilities")
                        self.assertEqual(defaults[key], "true" if enabled else "false")
                        self.assertEqual(any(name.endswith(app) for name in apps), enabled)
                        selected = simulate(flavor, desktop=session, **{key: "true"})
                        self.assertTrue(any(name.endswith(app) for name in selected))
                        self.assertFalse(simulate(flavor, desktop=session, **{key: "true --bad-option"}))
                    self.assertFalse(simulate(flavor, desktop=session, **dict.fromkeys(defaults, "false")))
            self.assertFalse(simulate(flavor, desktop="none", **defaults))
            all_groups = dict.fromkeys(("mobile", "utilities", "media", "office", "tools", "maps"), "true")
            self.assertFalse(simulate(flavor, desktop="", **all_groups))

    def test_hardware_is_independent_of_app_choices(self):
        for flavor in MANAGERS:
            with self.subTest(flavor=flavor):
                script = (ROOT / flavor / "desktop.sh").read_text()
                packages = re.search(r'^hardware_pkgs="([^"]+)"', script, re.M)[1].split()
                self.assertTrue({"bluez", "pipewire", "wireplumber", "alsa-utils"} <= set(packages))
                self.assertTrue({"wpasupplicant", "wpa_supplicant"} & set(packages))
                self.assertTrue({"alsa-ucm", "alsa-ucm-conf"} & set(packages))
                self.assertIn("$hardware_pkgs", script)
                self.assertNotIn("ANS_pkg_", script)

    def test_opensuse_chatty_requires_phosh_repo(self):
        self.assertIn("chatty", simulate("opensuse", desktop="phosh", sms="true"))
        for session in ("gnome-mobile", "plasma-mobile", "xfce", ""):
            self.assertFalse(simulate("opensuse", desktop=session, sms="true"))

    def test_kali_mobile_backends(self):
        catalog = tomllib.loads((ROOT / "catalog/desktops.toml").read_text())
        mobile = next(d for d in catalog["desktop"] if d["id"] == "plasma-mobile")
        required = {"network-manager", "wpasupplicant", "bluez", "modemmanager",
                    "wireplumber", "pipewire-pulse", "libspa-0.2-bluetooth", "alsa-ucm-conf"}
        self.assertFalse(required.difference(mobile["packages"]["kali"]))

    def test_kali(self):
        defaults = {f["key"][4:]: f["default"] for f in stage("kali")["field"]}
        args = simulate("kali", **defaults)
        self.assertEqual(args[args.index("install")+1:],
                         ("qmlkonsole dolphin angelfish plasma-dialer "
                          "spacebar plasma-phonebook kamoso koko kalk kclock").split())
        self.assertIn("firefox-esr", simulate("kali", desktop="xfce", browser="true"))
        args = simulate("kali", desktop="", packets="true", audit="true", files="true")
        self.assertIn("update", args)
        self.assertEqual(args[args.index("install")+1:], ["lynis", "tshark", "tcpdump"])


if __name__ == "__main__":
    unittest.main()
