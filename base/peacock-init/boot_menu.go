package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const defaultBootSeconds = 6

func validFlavorID(id string) bool {
	if id == "" || id[0] == '.' || len(id) > 63 {
		return false
	}
	for _, r := range id {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '-' || r == '_' || r == '.') {
			return false
		}
	}
	return true
}

// Never take a path from the UI. Only indices into this boot's snapshot
// of installed flavors are accepted. Skip symlinks and partial extractions.
func installedFlavors() []string {
	entries, err := os.ReadDir(flavorsRoot)
	if err != nil {
		return nil
	}
	var ids []string
	for _, entry := range entries {
		id := entry.Name()
		if !entry.IsDir() || !validFlavorID(id) {
			continue
		}
		root := filepath.Join(flavorsRoot, id)
		for _, init := range []string{"sbin/init", "sbin/openrc-init", "usr/bin/openrc-init", "usr/lib/systemd/systemd", "lib/systemd/systemd", "init"} {
			fi, err := os.Lstat(filepath.Join(root, init))
			if err == nil && (fi.Mode()&os.ModeSymlink != 0 || (fi.Mode().IsRegular() && fi.Mode()&0111 != 0)) {
				ids = append(ids, id)
				break
			}
		}
	}
	return ids
}

func bootTimeoutPath() string {
	return filepath.Join(filepath.Dir(activeFlavorFile), "boot-menu-seconds")
}

func bootSeconds() int {
	data, _ := os.ReadFile(bootTimeoutPath())
	n, err := strconv.Atoi(strings.TrimSpace(string(data)))
	if err != nil || n < 1 || n > 30 {
		return defaultBootSeconds
	}
	return n
}

func writeBootSetting(path, value string) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".boot-setting-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.WriteString(value + "\n"); err == nil {
		err = f.Chmod(0644)
	}
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

func saveBootSettings(id string, seconds int) error {
	if err := os.MkdirAll(filepath.Dir(activeFlavorFile), 0755); err != nil {
		return err
	}
	old := bootSeconds()
	if err := writeBootSetting(bootTimeoutPath(), strconv.Itoa(seconds)); err != nil {
		return err
	}
	if err := writeBootSetting(activeFlavorFile, id); err != nil {
		_ = writeBootSetting(bootTimeoutPath(), strconv.Itoa(old))
		return err
	}
	return nil
}

func chooseFlavor() string {
	ids := installedFlavors()
	if len(ids) == 0 {
		// Preserve older installations whose entry point is /bin/sh.
		id := activeFlavor()
		if info, err := os.Lstat(filepath.Join(flavorsRoot, id)); !validFlavorID(id) || err != nil || !info.IsDir() {
			fatalf("no installed flavor found")
			return ""
		}
		return id
	}
	if len(ids) == 1 {
		return ids[0]
	}
	data, _ := os.ReadFile(activeFlavorFile)
	selected := 0
	for i, id := range ids {
		if id == strings.TrimSpace(string(data)) {
			selected = i
		}
	}
	// Migrate before a one-time choice can claim the original default's setup.
	migrateLegacyOOBEState(ids[selected])
	if _, err := os.Stat(oobeBin); err != nil {
		return ids[selected]
	}
	args := []string{"--boot-menu", strconv.Itoa(bootSeconds()), strconv.Itoa(selected)}
	for _, id := range ids {
		name := flavorLabel(id)
		if name == "PeacockOS" {
			name = id
		}
		subtitle := "First-time setup"
		if _, err := os.Stat(oobeMarkerPath(id)); err == nil {
			subtitle = desktopLabel(oobeAnswersPath(id))
			if subtitle == "none" {
				subtitle = "Console"
			}
		}
		args = append(args, name, subtitle)
	}
	if splash.process != nil {
		splash.stop()
		defer splash.start("Continuing startup")
	}
	return runBootMenu(ids, selected, args)
}

// FD 3 carries one record per message. A responsive paused menu may wait
// indefinitely. A crashed or wedged UI must never leave PID 1 stuck.
func runBootMenu(ids []string, selected int, args []string) string {
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_SEQPACKET|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		return ids[selected]
	}
	defer syscall.Close(pair[0])
	child := os.NewFile(uintptr(pair[1]), "boot-menu")
	cmd := exec.Command(oobeBin, args...)
	cmd.ExtraFiles = []*os.File{child}
	if kmsgW != nil {
		cmd.Stderr = kmsgW
	}
	err = cmd.Start()
	child.Close()
	if err != nil {
		logf("boot menu: %v", err)
		return ids[selected]
	}
	defer func() {
		// The child closes its display before reporting a choice.
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	}()
	return menuSelection(pair[0], ids, selected, 8*time.Second)
}

func menuSelection(fd int, ids []string, selected int, timeout time.Duration) string {
	tv := syscall.NsecToTimeval(timeout.Nanoseconds())
	if syscall.SetsockoptTimeval(fd, syscall.SOL_SOCKET, syscall.SO_RCVTIMEO, &tv) != nil {
		return ids[selected]
	}
	var data [64]byte
	for {
		n, err := syscall.Read(fd, data[:])
		if err == syscall.EINTR {
			continue
		}
		if err != nil || n <= 0 || n == len(data) {
			logf("boot menu unavailable; using %s", ids[selected])
			break
		}
		msg := string(data[:n])
		if msg == "alive" {
			continue
		}
		parts := strings.Split(msg, " ")
		if len(parts) < 2 {
			break
		}
		i, err := strconv.Atoi(parts[1])
		if err != nil || i < 0 || i >= len(ids) {
			break
		}
		if parts[0] == "boot" && len(parts) == 2 {
			return ids[i]
		}
		if parts[0] != "save" || len(parts) != 3 {
			break
		}
		seconds, err := strconv.Atoi(parts[2])
		if err != nil || seconds < 1 || seconds > 30 {
			break
		}
		result := "ok"
		if err := saveBootSettings(ids[i], seconds); err != nil {
			logf("boot settings: %v", err)
			result = "error"
		} else {
			selected = i
		}
		if syscall.Sendto(fd, []byte(result), syscall.MSG_NOSIGNAL|syscall.MSG_DONTWAIT, nil) != nil {
			break
		}
	}
	return ids[selected]
}
