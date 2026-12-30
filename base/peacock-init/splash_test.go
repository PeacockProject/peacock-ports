package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

func fakeDisplay(t *testing.T) *bootDisplay {
	t.Helper()
	dir := t.TempDir()
	s := &bootDisplay{bin: filepath.Join(dir, "renderer"), dir: filepath.Join(dir, "run", "peacock")}
	if err := os.MkdirAll(s.dir, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(s.bin, []byte("#!/bin/sh\nexec sleep 30\n"), 0755); err != nil {
		t.Fatal(err)
	}
	s.start("Starting base services")
	t.Cleanup(s.stop)
	if s.process == nil {
		t.Fatal("no renderer")
	}
	return s
}

func TestDisplayHandoff(t *testing.T) {
	for _, kind := range []string{"systemd", "openrc", "runit", "legacy", "none"} {
		t.Run(kind, func(t *testing.T) {
			s := fakeDisplay(t)
			root := t.TempDir()
			switch kind {
			case "systemd":
				p := filepath.Join(root, "usr/lib/systemd/systemd")
				writeTestFile(t, p, "")
				if err := os.Chmod(p, 0755); err != nil {
					t.Fatal(err)
				}
				writeTestFile(t, filepath.Join(root, "etc/systemd/system/display-manager.service"), "")
			case "openrc":
				writeTestFile(t, filepath.Join(root, "etc/runlevels/default/peacock-splash"), "")
			case "runit":
				writeTestFile(t, filepath.Join(root, "etc/peacock/splash-runit"), "")
			}
			answers := filepath.Join(root, "answers")
			desktop := "Plasma Mobile"
			if kind == "none" {
				desktop = "none"
			}
			writeTestFile(t, answers, "[answers]\ndesktop = \""+desktop+"\"\n")
			s.prepare(root, answers, "")
			if s.desktop != desktop {
				t.Fatal(s.desktop)
			}
			if kind == "none" {
				if s.process != nil {
					t.Fatal("console blocked")
				}
				return
			}
			s.check(true, false)
			if kind == "legacy" {
				if s.process != nil {
					t.Fatal("legacy ready fallback")
				}
				return
			}
			if !s.hooked || s.process == nil {
				t.Fatal("flavor-ready stopped the display")
			}
			script, err := os.ReadFile(s.marker("release-display"))
			if err != nil {
				t.Fatal(err)
			}
			cmd := exec.Command("/bin/sh", "-c", strings.Replace(string(script), "/run/peacock", s.dir, 1))
			if err := cmd.Start(); err != nil {
				t.Fatal(err)
			}
			deadline := time.Now().Add(time.Second)
			for s.process != nil && time.Now().Before(deadline) {
				s.check(false, false)
				time.Sleep(time.Millisecond)
			}
			if err := cmd.Wait(); err != nil {
				t.Fatal(err)
			}
			if _, err := os.Stat(s.marker("splash-active")); !os.IsNotExist(err) || s.process != nil {
				t.Fatal("no release acknowledgment")
			}
		})
	}
}

func TestDisplayTimeoutAndMissingRenderer(t *testing.T) {
	s := fakeDisplay(t)
	s.check(false, true)
	if s.process != nil {
		t.Fatal("splash survived timeout")
	}
	s.bin = filepath.Join(t.TempDir(), "missing")
	s.failure(outcomeTimeout, "arch")
	if s.process != nil {
		t.Fatal("missing renderer")
	}
}

func TestSplashAroundWizard(t *testing.T) {
	save, bin, state := splash, oobeBin, oobeStateRoot
	defer func() { splash.stop(); splash, oobeBin, oobeStateRoot = save, bin, state }()
	fake := fakeDisplay(t)
	splash = *fake
	fake.process = nil
	oobeStateRoot = t.TempDir()
	oobeBin = filepath.Join(oobeStateRoot, "wizard")
	for _, code := range []string{"1", "0"} {
		old := splash.process.Pid
		script := "#!/bin/sh\nif kill -0 " + strconv.Itoa(old) + " 2>/dev/null; then exit 2; fi\ntouch " + oobeBin + ".ran\nexit " + code + "\n"
		if err := os.WriteFile(oobeBin, []byte(script), 0755); err != nil {
			t.Fatal(err)
		}
		maybeRunOOBE("arch", t.TempDir())
		if err := os.Remove(oobeBin + ".ran"); err != nil {
			t.Fatal("wizard did not own display")
		}
		if splash.process == nil || splash.process.Pid == old {
			t.Fatal("splash did not resume")
		}
	}
	before := splash.process
	maybeRunOOBE("arch", t.TempDir())
	if before != splash.process {
		t.Fatal("configured boot restarted renderer")
	}
}
