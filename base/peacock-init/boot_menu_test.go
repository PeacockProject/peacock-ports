package main

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func menuFixture(t *testing.T) {
	t.Helper()
	af, fr, ob, state := activeFlavorFile, flavorsRoot, oobeBin, oobeStateRoot
	t.Cleanup(func() { activeFlavorFile, flavorsRoot, oobeBin, oobeStateRoot = af, fr, ob, state })
	tmp := t.TempDir()
	activeFlavorFile = filepath.Join(tmp, "config/active-flavor")
	flavorsRoot = filepath.Join(tmp, "flavors")
	oobeBin = filepath.Join(tmp, "oobe")
	oobeStateRoot = filepath.Join(tmp, "state")
	writeTestFile(t, activeFlavorFile, "arch\n")
}
func addMenuFlavor(t *testing.T, id string) {
	t.Helper()
	path := filepath.Join(flavorsRoot, id, "sbin/init")
	writeTestFile(t, path, "#!/bin/sh\n")
	if err := os.Chmod(path, 0755); err != nil {
		t.Fatal(err)
	}
}
func TestFlavorChooser(t *testing.T) {
	menuFixture(t)
	addMenuFlavor(t, "arch")
	addMenuFlavor(t, ".staging")
	addMenuFlavor(t, "bad name")
	writeTestFile(t, filepath.Join(flavorsRoot, "failed/sbin/init"), "")
	if err := os.Symlink("arch", filepath.Join(flavorsRoot, "alias")); err != nil {
		t.Fatal(err)
	}
	script := "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$0.args\"\nprintf 'boot 1' >&3\n"
	if err := os.WriteFile(oobeBin, []byte(script), 0755); err != nil {
		t.Fatal(err)
	}
	if chooseFlavor() != "arch" {
		t.Fatal("wrong single flavor")
	}
	if _, err := os.Stat(oobeBin + ".args"); !os.IsNotExist(err) {
		t.Fatal("menu launched for single flavor")
	}
	addMenuFlavor(t, "debian")
	writeTestFile(t, filepath.Join(oobeStateRoot, ".done"), "done")
	writeTestFile(t, filepath.Join(oobeStateRoot, "answers.toml"), "[answers]\ndesktop = \"GNOME Mobile\"\n")
	if got := chooseFlavor(); got != "debian" {
		t.Fatalf("one-time choice: %q", got)
	}
	data, _ := os.ReadFile(oobeBin + ".args")
	if string(data) != "--boot-menu\n6\n0\nArch Linux\nGNOME Mobile\nDebian\nFirst-time setup\n" {
		t.Fatalf("menu parameters %q", data)
	}
	if activeFlavor() != "arch" {
		t.Fatal("one-time boot changed default")
	}
	if _, err := os.Stat(oobeMarkerPath("debian")); !os.IsNotExist(err) {
		t.Fatal("wrong setup marker")
	}
	if err := os.Remove(oobeBin); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, activeFlavorFile, "missing")
	if chooseFlavor() != "arch" {
		t.Fatal("missing default fallback")
	}
	writeTestFile(t, activeFlavorFile, "debian")
	if chooseFlavor() != "debian" {
		t.Fatal("missing menu fallback")
	}
}
func menuExchange(t *testing.T, requests ...string) (string, string) {
	t.Helper()
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_SEQPACKET, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer syscall.Close(pair[0])
	defer syscall.Close(pair[1])
	for _, msg := range requests {
		if _, err := syscall.Write(pair[1], []byte(msg)); err != nil {
			t.Fatal(err)
		}
	}
	got := menuSelection(pair[0], []string{"arch", "debian"}, 0, 25*time.Millisecond)
	var data [32]byte
	n, _, _ := syscall.Recvfrom(pair[1], data[:], syscall.MSG_DONTWAIT)
	if n > 0 {
		return got, string(data[:n])
	}
	return got, ""
}
func TestMenuProtocol(t *testing.T) {
	menuFixture(t)
	for _, s := range []string{"0", "-1", "31", "abc", ""} {
		writeTestFile(t, bootTimeoutPath(), s)
		if bootSeconds() != 6 {
			t.Fatalf("accepted %q", s)
		}
	}
	for _, s := range []string{"boot -1", "boot 5", "boot ../bad", "save 1 31", "save 1 0", "save 1 5 more", strings.Repeat("a", 128), "alive"} {
		got, reply := menuExchange(t, s)
		if got != "arch" || reply != "" || activeFlavor() != "arch" {
			t.Fatalf("bad fallback for %q", s)
		}
	}
	got, reply := menuExchange(t, "alive", "save 1 30", "boot 0")
	if got != "arch" || reply != "ok" || bootSeconds() != 30 || activeFlavor() != "debian" {
		t.Fatal("one-time boot after save")
	}
	got, reply = menuExchange(t, "save 1 1")
	if got != "debian" || reply != "ok" || bootSeconds() != 1 {
		t.Fatal("fallback after save")
	}
	if err := os.Remove(activeFlavorFile); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(activeFlavorFile, 0755); err != nil {
		t.Fatal(err)
	}
	got, reply = menuExchange(t, "save 1 10", "boot 0")
	if got != "arch" || reply != "error" || bootSeconds() != 1 {
		t.Fatal("failed save did not retain timeout")
	}
}
