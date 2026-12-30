package main

import (
	"bufio"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// Only PID 1 owns the renderer. Like the guest, it is reaped by supervise,
// never by a concurrent Cmd.Wait. No guest-supplied strings reach the display.
var splash = bootDisplay{bin: "/usr/bin/peacock-splash", dir: "/run/peacock"}

type bootDisplay struct {
	bin, dir string
	process  *os.Process
	socket   int
	desktop  string
	hooked   bool
}

func flavorLabel(id string) string {
	if name := map[string]string{"arch": "Arch Linux", "alpine": "Alpine Linux", "debian": "Debian", "fedora": "Fedora", "kali": "Kali Linux", "opensuse": "openSUSE", "void": "Void Linux"}[id]; name != "" {
		return name
	}
	return "PeacockOS"
}

func desktopLabel(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	answers := false
	lines := bufio.NewScanner(f)
	for lines.Scan() {
		line := strings.TrimSpace(lines.Text())
		if strings.HasPrefix(line, "[") {
			answers = line == "[answers]"
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if answers && ok && strings.TrimSpace(key) == "desktop" {
			switch label := strings.Trim(strings.TrimSpace(value), "\""); label {
			case "XFCE", "KDE Plasma", "GNOME", "GNOME Mobile", "Phosh", "Plasma Mobile", "Sway", "none":
				return label
			}
		}
	}
	return ""
}

func (s *bootDisplay) start(msg string) {
	if s.process != nil {
		return
	}
	sockets, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		return
	}
	input := os.NewFile(uintptr(sockets[0]), "splash")
	defer input.Close()
	cmd := exec.Command(s.bin, "--boot", msg, os.Getenv("PEACOCK_FBDEV"))
	cmd.Stdin = input
	if kmsgW != nil {
		cmd.Stderr = kmsgW
	}
	if err := cmd.Start(); err != nil {
		syscall.Close(sockets[1])
		logf("splash unavailable: %v", err)
		return
	}
	s.socket = sockets[1]
	s.process = cmd.Process
}

func (s *bootDisplay) status(msg string) {
	if s.process != nil {
		_ = syscall.Sendto(s.socket, []byte(msg), syscall.MSG_DONTWAIT|syscall.MSG_NOSIGNAL, nil)
	}
}

func (s *bootDisplay) marker(name string) string { return filepath.Join(s.dir, name) }

func (s *bootDisplay) released() {
	syscall.Close(s.socket)
	s.process.Release()
	s.process = nil
	_ = os.Remove(s.marker("splash-active"))
}

func (s *bootDisplay) stop() {
	if s.process == nil {
		return
	}
	_ = s.process.Signal(syscall.SIGTERM)
	deadline := time.Now().Add(180 * time.Millisecond)
	for {
		pid, err := syscall.Wait4(s.process.Pid, nil, syscall.WNOHANG, nil)
		if pid > 0 || err == syscall.ECHILD {
			break
		}
		if time.Now().After(deadline) {
			_ = s.process.Kill()
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	s.released()
}

// Runs in the flavor. mkdir is atomic, cannot truncate a file through a
// symlink, and works in PID namespaces. Never make a greeter depend on L1.
const releaseDisplay = `#!/bin/sh
d=/run/peacock
[ -e "$d/splash-active" ] || exit 0
mkdir "$d/display-handoff" 2>/dev/null || :
i=0
while [ -e "$d/splash-active" ] && [ "$i" -lt 20 ]; do
 sleep 0.025 || break
 i=$((i+1))
done
exit 0
`

func isConsoleUnit(unit string) bool {
	switch unit {
	case "emergency.target", "rescue.target", "multi-user.target":
		return true
	}
	return false
}

func (s *bootDisplay) prepare(root, answers, unit string) {
	if s.process == nil {
		return
	}
	s.desktop = desktopLabel(answers)
	s.hooked = false
	_ = os.Remove(s.marker("display-handoff"))
	if s.desktop == "none" || isConsoleUnit(unit) {
		s.stop()
		return
	}
	if err := os.WriteFile(s.marker("release-display"), []byte(releaseDisplay), 0644); err != nil {
		s.stop()
		return
	}
	if flavorInitProfile(root).systemd {
		// /run is a shared bind mount. Transient drop-ins also work for existing installs.
		for _, name := range []string{"display-manager", "sddm", "lightdm", "gdm", "gdm3"} {
			dir := filepath.Join(filepath.Dir(s.dir), "systemd/system", name+".service.d")
			if err := os.MkdirAll(dir, 0755); err != nil {
				continue
			}
			const pre = "[Service]\nExecStartPre=-/bin/sh /run/peacock/release-display\n"
			err := os.WriteFile(filepath.Join(dir, "90-peacock-splash.conf"), []byte(pre), 0644)
			if err == nil && name == "display-manager" {
				_, err := os.Lstat(filepath.Join(root, "etc/systemd/system/display-manager.service"))
				s.hooked = err == nil
			}
		}
	} else {
		for _, rel := range []string{"etc/runlevels/default/peacock-splash", "etc/peacock/splash-runit"} {
			if _, err := os.Lstat(filepath.Join(root, rel)); err == nil {
				s.hooked = true
			}
		}
	}
	if err := os.Mkdir(s.marker("splash-active"), 0755); err != nil {
		s.stop()
	}
}

func (s *bootDisplay) check(ready, expired bool) {
	if s.process == nil {
		return
	}
	_, err := os.Lstat(s.marker("display-handoff"))
	if err == nil || expired || (ready && !s.hooked) {
		s.stop()
	}
}

func (s *bootDisplay) failure(reason outcome, flavor string) {
	msg := "!Boot failed. " + flavorLabel(flavor) + " stopped."
	if reason == outcomeTimeout {
		msg = "!Boot failed. " + flavorLabel(flavor) + " timed out."
	}
	s.start(msg)
	// Allow a readable warning only on the failure path. Skip the delay
	// entirely on headless systems where the renderer immediately exits.
	if s.process == nil {
		return
	}
	deadline := time.Now().Add(2200 * time.Millisecond)
	for time.Now().Before(deadline) {
		pid, err := syscall.Wait4(s.process.Pid, nil, syscall.WNOHANG, nil)
		if pid > 0 || err == syscall.ECHILD {
			s.released()
			return
		}
		time.Sleep(40 * time.Millisecond)
	}
	s.stop()
}
