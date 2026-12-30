// Command peacock-init is the PeacockOS base supervisor and PID 1.
//
// In the flipped boot model the Peacock base IS the root filesystem
// (LABEL=ROOT). The initramfs switch_roots into it and execs /sbin/init,
// which is this program. peacock-init then:
//
//  1. mounts the base's own pseudo-filesystems (/proc /sys /dev /run) and makes
//     the base mount tree private,
//  2. starts the async network/time daemon (Wi-Fi + NTP) and leaves it running
//     in the background while the rest of boot proceeds,
//  3. selects a flavor (default from /etc/peacock/active-flavor),
//  4. bind-mounts the base-owned trees (/apps /compat /data) and /dev /run
//     into the flavor root under /flavors/<active>,
//  5. enters the flavor in its OWN PID + mount namespace (the flavor's init
//     becomes PID 1 of that namespace), and
//  6. stays resident as PID 1: reaps orphans, watches for the flavor's
//     boot-ready signal vs a timeout, and on crash/timeout drops into the
//     existing PRP recovery partition — never a hard reset.
//
// Namespaces need CONFIG_PID_NS in the device kernel; peacock-init probes at
// runtime and degrades to a plain chroot (phase-1 behavior) when they're
// unavailable.
package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
)

const (
	prpLabel      = "PRP_ROOTFS"
	recoveryMount = "/recovery"
	bootTimeout   = 90 * time.Second
	logPrefix     = "peacock-init: "
	// cloneNewCgroup is CLONE_NEWCGROUP; Go's syscall package doesn't define it.
	cloneNewCgroup = 0x02000000
)

// Base-owned paths. /etc/peacock holds L1 configuration and boot state;
// /var/lib/peacock holds persistent state; /var/log/peacock holds logs.
const (
	peacockConfigDir = "/etc/peacock"
	peacockStateDir  = "/var/lib/peacock"
	peacockLogDir    = "/var/log/peacock"

	// legacyPeacockRoot is the retired overlay tree. It is only read once by
	// migrateLegacyPeacockTree so images built before its removal keep their
	// flavor, network, and OOBE state.
	legacyPeacockRoot = "/peacock"
)

// These are vars (not consts) so tests can point them at a sandbox or
// shorten a delay; production values are the real on-base paths.
var (
	// readyFile lives under /run/peacock, which is bind-mounted into the
	// flavor before entry. systemd, OpenRC, and Void's runit all skip an
	// existing /run mountpoint, so the bind survives flavor boot. The flavor
	// writes here when it reaches its default runlevel and the base watches
	// for it.
	readyFile         = "/run/peacock/flavor-ready"
	runtimeFlavorFile = "/run/peacock/active-flavor"
	activeFlavorFile  = peacockConfigDir + "/active-flavor"
	flavorsRoot       = "/flavors"

	// oobeStateRoot holds per-flavor first-boot state. The old layout was
	// global (/var/lib/peacock/oobe/.done + answers.toml); migrateLegacyOOBEState
	// moves it to <root>/<flavor>/ once, for the flavor that was active when the
	// base was upgraded.
	oobeStateRoot = peacockStateDir + "/oobe"

	// ftr-agent is the privileged L1 package broker. It listens on a tmpfs
	// socket under /run (already bind-mounted into the flavor) so it does not
	// depend on a base-owned overlay tree. systemd, OpenRC, and Void's runit
	// all skip an existing /run mountpoint, so the bind survives flavor entry.
	// peacock-install is the unprivileged client copied into each flavor root
	// before entry.
	agentBin        = "/usr/bin/ftr-agent"
	agentSocketDir  = "/run/peacock"
	flavorClientSrc = "/usr/bin/peacock-install"

	// agentRestartDelay keeps a broken agent (e.g. bind failure) from
	// hot-looping. Tests shorten it.
	agentRestartDelay = time.Second
)

// baseOwnedTrees persist across distro swaps and are bind-mounted into the
// active flavor — the meta-distro payoff. /etc/peacock and /var/lib/peacock
// stay L1-only; the flavor-ready marker and broker socket use /run/peacock.
var baseOwnedTrees = []string{"/apps", "/compat", "/data"}

// Device packages stage flavor-facing quirks (udev rules, Xorg snippets, …)
// under deviceOverlaySrc. peacock-init mounts that base-owned tree at
// deviceOverlayRun — under /run, which stageFlavorRoot already shares with the
// guest — and projects each file as a symlink into the active flavor root.
// Device support therefore stays in the base layer instead of every flavor
// blueprint. Tests override both paths.
var (
	deviceOverlaySrc = "/usr/lib/peacock/device/rootfs"
	deviceOverlayRun = "/run/peacock/device"
)

// pseudoMounts are the kernel pseudo-filesystems the base itself needs.
var pseudoMounts = []struct{ source, target, fstype, data string }{
	{"proc", "/proc", "proc", ""},
	{"sysfs", "/sys", "sysfs", ""},
	{"devtmpfs", "/dev", "devtmpfs", ""},
	{"tmpfs", "/run", "tmpfs", ""},
	// /tmp must exist and be world-writable on every boot (udhcpc, the OOBE's
	// blueprint fetch, build/zig tmp). A fresh tmpfs guarantees it and never accrues cruft.
	{"tmpfs", "/tmp", "tmpfs", "mode=1777"},
}

// childEnv is the environment peacock-init hands every child it execs (the OOBE, peacock-net, and
// the flavor init). PID 1 starts with an empty environment, so without an explicit PATH children
// can't find mount/ip/wpa_supplicant/udhcpc/curl and every base-context script breaks.
var childEnv = []string{
	"PATH=/usr/sbin:/usr/bin:/sbin:/bin",
	"TERM=linux",
	"container=peacock",
}

type outcome int

const (
	outcomeCrash    outcome = iota // init exited unexpectedly (before ready / abnormally) -> recovery
	outcomeTimeout                 // never signaled ready in time -> recovery
	outcomeReboot                  // clean reboot requested (systemd container exit 133)
	outcomePoweroff                // clean poweroff/halt (systemd container exit 0)
)

func (o outcome) String() string {
	switch o {
	case outcomeTimeout:
		return "boot timeout"
	case outcomeReboot:
		return "reboot requested"
	case outcomePoweroff:
		return "powered off"
	default:
		return "init crashed"
	}
}

// systemdExitReboot is the exit code systemd uses, as a container/namespace PID 1,
// to tell its manager to reboot (EXIT_FORCE_RESTART). A clean poweroff/halt exits 0.
const systemdExitReboot = 133

// kmsgW, when open, mirrors every log line to /dev/kmsg so peacock-init's
// decisions (flavor entry, boot outcome, recovery) survive in the kernel ring
// buffer and show up in `dmesg` even after it drops to PRP recovery. Console
// output alone is lost on the handoff.
var kmsgW *os.File

func openKmsg() {
	if kmsgW != nil {
		return
	}
	if f, err := os.OpenFile("/dev/kmsg", os.O_WRONLY, 0); err == nil {
		kmsgW = f
	}
}

func logf(format string, a ...interface{}) {
	msg := logPrefix + fmt.Sprintf(format, a...) + "\n"
	fmt.Fprint(os.Stderr, msg)
	if kmsgW != nil {
		fmt.Fprint(kmsgW, msg)
	}
}

func main() {
	openKmsg()
	logf("starting (pid %d)", os.Getpid())

	earlyMounts()
	openKmsg() // retry once /dev (devtmpfs) is mounted
	splash.start("Starting base services")

	// Images built before /peacock was retired still carry their flavor,
	// network, and OOBE state there. Move it before anything reads the new
	// locations.
	migrateLegacyPeacockTree(legacyPeacockRoot, peacockConfigDir, peacockStateDir, peacockLogDir)

	runDebugNet()    // USB networking for setup, independent of developer access
	startNTPDaemon() // async NTP clock sync; consumes netd.state, publishes timed.state

	flavor := chooseFlavor()
	root := filepath.Join(flavorsRoot, flavor)
	if !isDir(root) {
		fatalf("active flavor %q has no rootfs at %s", flavor, root)
	}
	// A configured desktop can own the radio from the start. Launching the
	// base daemon and immediately stopping it races creation of netd.pid.
	_, markerErr := os.Stat(oobeMarkerPath(flavor))
	baseWifi := markerErr != nil || flavorWifiManager(root) == ""
	if baseWifi {
		startNetDaemon()
	}
	// /etc/peacock stays L1-only, but /run/peacock is bind-mounted into the
	// guest. Publish the name there so tools inside the flavor (`ftr flavor`)
	// do not need to infer it from the mount table.
	if err := publishRuntimeFlavor(flavor); err != nil {
		logf("warning: publish active flavor: %v", err)
	}
	splash.status("Preparing " + flavorLabel(flavor))
	useNS := namespacesSupported()
	logf("active flavor: %s (%s); namespaces=%v", flavor, root, useNS)

	// Device quirks live in the base, but a flavor's udev/Xorg read the
	// flavor's own /etc. Mount the base-owned overlay under /run before the
	// recursive /run bind, then project it into the active flavor root.
	if err := stageDeviceOverlay(); err != nil {
		logf("device overlay: %v (continuing without it)", err)
	}
	if err := stageFlavorRoot(root, useNS); err != nil {
		fatalf("staging flavor root: %v", err)
	}
	projectDeviceOverlay(root)

	maybeRunOOBE(flavor, root) // first boot: configure the freshly-installed flavor before entering it

	// The base daemon owns wlan0 while it runs. A flavor that ships its own
	// Wi-Fi manager must take the radio over, or the two will fight over
	// wpa_supplicant/DHCP. Flavors without one (e.g. systemd-networkd and no
	// Wi-Fi supplicant) keep using the base connection after entry. The clock
	// daemon keeps running either way: it falls back to the route table when
	// peacock-net is gone, so the flavor's manager still gets NTP.
	if mgr := flavorWifiManager(root); mgr != "" {
		logf("handing wlan0 to %s", mgr)
		if baseWifi {
			stopNetDaemon()
		}
		// The flavor has no kernel modules of its own.
		runHardwareStep(netdBin, "prepare")
	} else if !baseWifi {
		startNetDaemon()
	}

	splash.status("Initializing hardware")
	runHardwareStep("/usr/lib/peacock/device/hardware-init")

	// The broker and its client are installed before flavor entry. The agent
	// stays in the L1 mount namespace; the client is copied into the guest.
	agentPID := startAgent()
	installFlavorClient(root)

	splash.prepare(root, oobeAnswersPath(flavor), kernelSystemdUnit())
	splash.status("Starting " + flavorLabel(flavor))
	initPath := flavorInitPath(root)
	_ = os.Remove(readyFile) // clear any stale ready marker
	logf("entering flavor (init=%s) via %s", initPath, entryMode(useNS))
	child, err := startFlavor(root, initPath, useNS)
	if err != nil {
		fatalf("starting flavor init: %v", err)
	}

	startDevSSH(flavor, child.Process.Pid, useNS)
	res, killPID := supervise(child.Process.Pid, agentPID)
	splash.stop()
	switch res {
	case outcomeReboot:
		logf("flavor requested reboot")
		shutdownDevice(true)
	case outcomePoweroff:
		logf("flavor powered off")
		shutdownDevice(false)
	default:
		logf("flavor %s — entering recovery", res)
		enterRecovery(killPID, res, flavor)
	}

	// shutdownDevice/enterRecovery only return on failure; keep PID 1 alive.
	haltLoud("recovery returned")
}

// oobeBin is the first-boot setup binary. It is a var so tests can point it at
// a fake; production always uses the base's /sbin/peacock-oobe.
var oobeBin = "/sbin/peacock-oobe"

// oobeStateDir returns the per-flavor state directory. Each flavor gets its own
// answers.toml + .done, so adding a second flavor gives it its own first-boot
// setup instead of inheriting the first flavor's "already configured" marker.
func oobeStateDir(flavor string) string {
	return filepath.Join(oobeStateRoot, flavor)
}

func oobeMarkerPath(flavor string) string {
	return filepath.Join(oobeStateDir(flavor), ".done")
}

func oobeAnswersPath(flavor string) string {
	return filepath.Join(oobeStateDir(flavor), "answers.toml")
}

// migrateLegacyOOBEState moves the pre-per-flavor global marker/answers to the
// flavor that is active now. Before this change there was only one global
// marker, so it unambiguously belongs to the flavor that was installed first.
// The legacy marker is consumed even when the per-flavor marker already exists,
// so it can never be attributed to a different flavor on a later boot.
func migrateLegacyOOBEState(flavor string) {
	legacyMarker := filepath.Join(oobeStateRoot, ".done")
	legacyAnswers := filepath.Join(oobeStateRoot, "answers.toml")
	_, markerErr := os.Lstat(legacyMarker)
	_, answersErr := os.Lstat(legacyAnswers)
	if markerErr != nil && answersErr != nil {
		return
	}
	dir := oobeStateDir(flavor)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		logf("OOBE state: mkdir %s: %v", dir, err)
		return
	}
	if markerErr == nil {
		marker := oobeMarkerPath(flavor)
		if _, err := os.Lstat(marker); os.IsNotExist(err) {
			if err := os.WriteFile(marker, []byte("done\n"), 0o644); err != nil {
				logf("OOBE state: migrate marker: %v", err)
			}
		}
		if err := os.Remove(legacyMarker); err != nil && !os.IsNotExist(err) {
			logf("OOBE state: remove legacy marker: %v", err)
		}
		logf("migrated legacy OOBE marker to flavor %q", flavor)
	}
	if answersErr == nil {
		dst := oobeAnswersPath(flavor)
		if _, err := os.Lstat(dst); os.IsNotExist(err) {
			if err := os.Rename(legacyAnswers, dst); err != nil {
				logf("OOBE state: migrate answers: %v", err)
			}
		} else if err := os.Remove(legacyAnswers); err != nil && !os.IsNotExist(err) {
			logf("OOBE state: remove legacy answers: %v", err)
		}
	}
}

// maybeRunOOBE runs the first-boot OOBE once per flavor, BEFORE the flavor's
// own init starts — it configures the freshly-installed flavor (account,
// hostname, desktop, timezone, …) by applying the flavor's signed configure
// blueprint via chroot into `root`. Skipped once the per-flavor marker exists.
// Non-fatal: a failed/aborted OOBE leaves no marker, so it re-runs next boot
// (resuming via the blueprint stage_status), and we enter the flavor
// regardless. The flavor-ready watchdog only starts after flavor entry, so
// however long the OOBE (and its DE download) takes, it never trips the timeout.
func maybeRunOOBE(flavor, root string) {
	migrateLegacyOOBEState(flavor)
	marker := oobeMarkerPath(flavor)
	if _, err := os.Stat(marker); err == nil {
		return // already configured
	}
	if _, err := os.Stat(oobeBin); err != nil {
		return // no OOBE installed (older base) — boot straight in
	}
	// The wizard persists answers and its marker under the per-flavor state
	// dir; the touch debug log lives under /var/log/peacock. Create both before
	// exec so a first boot with no prior state can write them.
	if err := os.MkdirAll(oobeStateDir(flavor), 0o755); err != nil {
		logf("OOBE state: mkdir %s: %v (entering flavor; will retry next boot)", oobeStateDir(flavor), err)
		return
	}
	_ = os.MkdirAll(peacockLogDir, 0o755)
	answers := oobeAnswersPath(flavor)
	logf("first boot for flavor %q — running OOBE (%s)", flavor, oobeBin)
	if splash.process != nil {
		splash.stop()
		defer splash.start("Preparing " + flavorLabel(flavor))
	}
	cmd := exec.Command(oobeBin, "--root", root, "--answers", answers)
	cmd.Env = childEnv
	cmd.Stdin = os.Stdin
	cmd.Stdout, cmd.Stderr = kmsgW, kmsgW
	if err := cmd.Start(); err != nil {
		logf("OOBE did not start: %v (entering flavor; will retry next boot)", err)
		return
	}
	// Pick up double-forked helpers (pacman, curl, mkinitcpio, ...) while the
	// OOBE runs. supervise() does not start until after flavor entry, so
	// without this they sit as zombies for the whole install.
	stopReaper := make(chan struct{})
	go reapOrphansWhile(cmd.Process.Pid, stopReaper)
	err := cmd.Wait()
	close(stopReaper)
	if err != nil {
		logf("OOBE did not complete: %v (entering flavor; will retry next boot)", err)
		return
	}
	_ = os.MkdirAll(filepath.Dir(marker), 0o755)
	_ = os.WriteFile(marker, []byte("done\n"), 0o644)
	logf("OOBE complete for flavor %q", flavor)
}

// migrateLegacyPeacockTree moves state left by images built before the
// /peacock overlay was retired. Known files are relocated; unknown leftovers
// are preserved and the legacy root is removed only when it is empty.
func migrateLegacyPeacockTree(legacyRoot, configDir, stateDir, logDir string) {
	if !isDir(legacyRoot) {
		return
	}
	moves := []struct{ old, new string }{
		{filepath.Join(legacyRoot, "etc/active-flavor"), filepath.Join(configDir, "active-flavor")},
		{filepath.Join(legacyRoot, "etc/blueprints-base"), filepath.Join(configDir, "blueprints-base")},
		{filepath.Join(legacyRoot, "etc/network/wpa.conf"), filepath.Join(configDir, "network/wpa.conf")},
		{filepath.Join(legacyRoot, "etc/network/wifi-country"), filepath.Join(configDir, "network/wifi-country")},
		{filepath.Join(legacyRoot, "etc/oobe/.done"), filepath.Join(stateDir, "oobe/.done")},
		{filepath.Join(legacyRoot, "etc/oobe/answers.toml"), filepath.Join(stateDir, "oobe/answers.toml")},
		{filepath.Join(legacyRoot, "etc/oobe/touch-debug.log"), filepath.Join(logDir, "oobe-touch-debug.log")},
	}
	for _, m := range moves {
		moveLegacyFile(m.old, m.new)
	}
	// The old ready marker is per-boot state; never carry it into /run.
	_ = os.Remove(filepath.Join(legacyRoot, ".flavor-ready"))
	// Remove the known directories if the moves emptied them. os.Remove
	// refuses non-empty dirs, so unknown content keeps the legacy root alive.
	for _, d := range []string{"etc/network", "etc/oobe", "etc"} {
		_ = os.Remove(filepath.Join(legacyRoot, d))
	}
	if err := os.Remove(legacyRoot); err != nil && !os.IsNotExist(err) {
		logf("legacy /peacock has unexpected content; leaving it in place")
	}
}

// moveLegacyFile renames old to new, creating new's parent. If new already
// exists (a partially migrated image), the old copy is dropped.
func moveLegacyFile(old, new string) {
	if _, err := os.Lstat(old); err != nil {
		return
	}
	if _, err := os.Lstat(new); err == nil {
		_ = os.Remove(old)
		return
	}
	if err := os.MkdirAll(filepath.Dir(new), 0o755); err != nil {
		logf("migrate %s: mkdir %s: %v", old, filepath.Dir(new), err)
		return
	}
	if err := os.Rename(old, new); err != nil {
		logf("migrate %s -> %s: %v", old, new, err)
		return
	}
	logf("migrated %s -> %s", old, new)
}

// startAgent launches ftr-agent in the L1 mount namespace and returns its PID
// (0 when the binary is absent or disabled). supervise() restarts it if it
// exits while the flavor is running. The agent is intentionally not run in the
// flavor's namespace: it needs to mutate the base rootfs, not the guest.
func startAgent() int {
	if os.Getenv("PEACOCK_DISABLE_AGENT") == "1" {
		return 0
	}
	if _, err := os.Stat(agentBin); err != nil {
		logf("ftr-agent not installed; skipping L1 package broker")
		return 0
	}
	if err := os.MkdirAll(agentSocketDir, 0o755); err != nil {
		logf("ftr-agent: mkdir %s: %v", agentSocketDir, err)
		return 0
	}
	cmd := exec.Command(agentBin)
	cmd.Env = childEnv
	if kmsgW != nil {
		cmd.Stdout = kmsgW
		cmd.Stderr = kmsgW
	} else {
		cmd.Stdout = os.Stderr
		cmd.Stderr = os.Stderr
	}
	if err := cmd.Start(); err != nil {
		logf("ftr-agent start: %v", err)
		return 0
	}
	logf("ftr-agent started (pid %d, socket %s/ftr.sock)",
		cmd.Process.Pid, agentSocketDir)
	return cmd.Process.Pid
}

// installFlavorClient copies the static peacock-install client into the
// flavor root so users inside L2 can reach the broker by name. It is
// refreshed on every boot, which also keeps it in sync after a base upgrade.
func installFlavorClient(root string) {
	data, err := os.ReadFile(flavorClientSrc)
	if err != nil {
		return // older base without the client
	}
	dir := filepath.Join(root, "usr", "local", "bin")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		logf("peacock-install: mkdir %s: %v", dir, err)
		return
	}
	dst := filepath.Join(dir, "peacock-install")
	if err := os.WriteFile(dst, data, 0o755); err != nil {
		logf("peacock-install: write %s: %v", dst, err)
		return
	}
	_ = os.Chmod(dst, 0o755)
	logf("peacock-install installed in flavor at %s", dst)
}

// netdBin is the base Wi-Fi daemon (peacock-net). A var so tests can point it
// at a fake.
var netdBin = "/sbin/peacock-net"

// startNetDaemon launches `peacock-net daemon` in the background. The daemon
// connects saved Wi-Fi asynchronously, publishing its state under /run/peacock;
// peacock-init and the OOBE never wait on it. It is a direct child of PID 1,
// which reaps it if it exits.
func startNetDaemon() bool {
	if _, err := os.Stat(netdBin); err != nil {
		logf("peacock-net not installed; network stays unmanaged")
		return false
	}
	cmd := exec.Command(netdBin, "daemon")
	cmd.Env = childEnv
	out := io.Writer(os.Stderr)
	if kmsgW != nil {
		out = kmsgW
	}
	cmd.Stdout, cmd.Stderr = out, out
	if err := cmd.Start(); err != nil {
		logf("peacock-net daemon failed to start: %v", err)
		return false
	}
	logf("peacock-net daemon started (pid %d)", cmd.Process.Pid)
	return true
}

// stopNetDaemon asks the daemon to release wlan0 (terminate its supplicant and
// flush the address) before a flavor's own Wi-Fi manager starts.
func stopNetDaemon() {
	if _, err := os.Stat(netdBin); err != nil {
		return
	}
	cmd := exec.Command(netdBin, "stop")
	cmd.Env = childEnv
	out := io.Writer(os.Stderr)
	if kmsgW != nil {
		out = kmsgW
	}
	cmd.Stdout, cmd.Stderr = out, out
	if err := cmd.Run(); err != nil {
		logf("peacock-net stop: %v", err)
	}
}

// ntpdBin is the base clock daemon (peacock-ntp). A var so tests can point it
// at a fake.
var ntpdBin = "/sbin/peacock-ntp"

// startNTPDaemon launches `peacock-ntp daemon` in the background. The daemon
// waits for peacock-net to report online (or a real non-USB default route when
// peacock-net is not running), sets the clock via NTP, and publishes its state
// under /run/peacock. Time is a separate concern from connectivity, so it is a
// separate binary/package that depends on peacock-net. Like the net daemon it
// is a direct child of PID 1, which reaps it if it exits.
func startNTPDaemon() bool {
	if _, err := os.Stat(ntpdBin); err != nil {
		logf("peacock-ntp not installed; clock stays unmanaged")
		return false
	}
	cmd := exec.Command(ntpdBin, "daemon")
	cmd.Env = childEnv
	out := io.Writer(os.Stderr)
	if kmsgW != nil {
		out = kmsgW
	}
	cmd.Stdout, cmd.Stderr = out, out
	if err := cmd.Start(); err != nil {
		logf("peacock-ntp daemon failed to start: %v", err)
		return false
	}
	logf("peacock-ntp daemon started (pid %d)", cmd.Process.Pid)
	return true
}

// stopNTPDaemon asks the clock daemon to stop and clear its state. Called before
// recovery, which owns the clock itself; a flavor's Wi-Fi handoff keeps the
// clock daemon running because it falls back to the route table.
func stopNTPDaemon() {
	if _, err := os.Stat(ntpdBin); err != nil {
		return
	}
	cmd := exec.Command(ntpdBin, "stop")
	cmd.Env = childEnv
	out := io.Writer(os.Stderr)
	if kmsgW != nil {
		out = kmsgW
	}
	cmd.Stdout, cmd.Stderr = out, out
	if err := cmd.Run(); err != nil {
		logf("peacock-ntp stop: %v", err)
	}
}

// Hardware failures must not prevent flavor entry or USB recovery.
func runHardwareStep(path string, args ...string) {
	if !isExec(path) {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.Env = childEnv
	cmd.Stdout, cmd.Stderr = os.Stderr, os.Stderr
	if kmsgW != nil {
		cmd.Stdout, cmd.Stderr = kmsgW, kmsgW
	}
	if err := cmd.Run(); err != nil {
		logf("hardware step %s %v: %v", path, args, err)
	}
}

// flavorWifiManager reports the enabled Wi-Fi manager in the flavor root, if
// any. Presence is detected from enabled units (systemd) or runlevel symlinks
// (OpenRC), not from a binary merely being installed. systemd-networkd alone
// is not a Wi-Fi manager: it only configures links it has a .network for, and
// it cannot associate without a supplicant.
func flavorWifiManager(root string) string {
	hasBackend := false
	for _, bin := range []string{"usr/sbin/wpa_supplicant", "usr/bin/wpa_supplicant", "sbin/wpa_supplicant", "usr/lib/iwd/iwd", "usr/libexec/iwd", "usr/bin/iwd"} {
		if isExec(filepath.Join(root, bin)) {
			hasBackend = true
			break
		}
	}
	systemdNames := []string{
		"NetworkManager.service",
		"iwd.service",
		"wpa_supplicant.service",
		"connman.service",
	}
	wantsDirs, _ := filepath.Glob(filepath.Join(root, "etc/systemd/system/*.wants"))
	for _, dir := range wantsDirs {
		for _, name := range systemdNames {
			if name == "NetworkManager.service" && !hasBackend {
				continue
			}
			if _, err := os.Lstat(filepath.Join(dir, name)); err == nil {
				return name
			}
		}
	}
	openrcNames := []string{"NetworkManager", "networkmanager", "iwd", "wpa_supplicant", "connman"}
	for _, lvl := range []string{"boot", "default"} {
		for _, name := range openrcNames {
			if strings.EqualFold(name, "NetworkManager") && !hasBackend {
				continue
			}
			if _, err := os.Lstat(filepath.Join(root, "etc/runlevels", lvl, name)); err == nil {
				return name
			}
		}
	}
	return ""
}

// Start USB SSH only for a fully configured flavor with explicit consent.
// The helper needs the live flavor PID to enter its mount and PID namespaces.
func devModeEnabled(state string) bool {
	if _, err := os.Stat(filepath.Join(state, ".done")); err != nil {
		return false
	}
	flag, err := os.ReadFile(filepath.Join(state, "dev-mode"))
	return err == nil && string(flag) == "enabled\n"
}

func startDevSSH(flavor string, pid int, useNS bool) {
	if !devModeEnabled(oobeStateDir(flavor)) {
		return
	}
	mode := "chroot"
	if useNS {
		mode = "namespace"
	}
	cmd := exec.Command("/sbin/peacock-devssh", fmt.Sprint(pid), mode)
	cmd.Env = childEnv
	cmd.Stdout, cmd.Stderr = kmsgW, kmsgW
	if err := cmd.Start(); err != nil {
		logf("USB developer SSH failed to start: %v", err)
		return
	}
	// supervise reaps this child along with the other base services.
	logf("Dev mode: passwordless root over USB for base and %s", flavor)
}

// PID 1 and OOBE can both request USB networking. The helper serializes them.
func runDebugNet() {
	const helper = "/sbin/peacock-netdbg"
	if st, err := os.Stat(helper); err != nil || st.Mode()&0o111 == 0 {
		return
	}
	logf("starting USB debug net (%s)", helper)
	cmd := exec.Command(helper)
	cmd.Env = childEnv
	cmd.Stdout, cmd.Stderr = kmsgW, kmsgW
	if err := cmd.Start(); err != nil {
		logf("peacock-netdbg failed to start: %v", err)
		return
	}
	go func() { _ = cmd.Wait() }() // reap; don't block boot
}

// shutdownDevice syncs and powers off (or reboots) the real hardware. Called
// when the flavor's init shut down CLEANLY — peacock-init is the system's PID 1,
// so it owns the actual reboot()/poweroff. The flavor already stopped its own
// services before exiting, so a sync + reboot syscall is enough.
func shutdownDevice(reboot bool) {
	cmd := syscall.LINUX_REBOOT_CMD_POWER_OFF
	action := "powering off"
	if reboot {
		cmd = syscall.LINUX_REBOOT_CMD_RESTART
		action = "rebooting"
	}
	logf("%s device", action)
	syscall.Sync()
	if err := syscall.Reboot(cmd); err != nil {
		logf("reboot syscall failed: %v", err)
	}
}

// earlyMounts mounts the base pseudo-filesystems and makes the base mount tree
// private so a flavor's namespace mounts can't propagate back to the host.
func earlyMounts() {
	for _, m := range pseudoMounts {
		if isMountpoint(m.target) {
			continue
		}
		_ = os.MkdirAll(m.target, 0o755)
		if err := syscall.Mount(m.source, m.target, m.fstype, 0, m.data); err != nil {
			logf("warning: mount %s on %s: %v", m.fstype, m.target, err)
		}
	}
	if err := syscall.Mount("", "/", "", syscall.MS_REC|syscall.MS_PRIVATE, ""); err != nil {
		logf("warning: make-rprivate /: %v", err)
	}
}

// namespacesSupported reports whether the kernel exposes PID namespaces.
func namespacesSupported() bool {
	if _, err := os.Stat("/proc/self/ns/pid"); err != nil {
		return false
	}
	// A cheap functional check: unsharing a throwaway nothing-flag always
	// succeeds; the file presence above is the real signal. Keep it simple.
	return true
}

func entryMode(useNS bool) string {
	if useNS {
		return "PID+mount namespace"
	}
	return "chroot"
}

// publishRuntimeFlavor writes the active flavor name under /run/peacock, which
// is bind-mounted into the guest. The saved default can differ from the runtime choice.
func publishRuntimeFlavor(flavor string) error {
	if err := os.MkdirAll(filepath.Dir(runtimeFlavorFile), 0o755); err != nil {
		return err
	}
	return os.WriteFile(runtimeFlavorFile, []byte(flavor+"\n"), 0o644)
}

func activeFlavor() string {
	if data, err := os.ReadFile(activeFlavorFile); err == nil {
		if name := strings.TrimSpace(string(data)); name != "" {
			return name
		}
	}
	if entries, err := os.ReadDir(flavorsRoot); err == nil {
		var dirs []string
		for _, e := range entries {
			if e.IsDir() {
				dirs = append(dirs, e.Name())
			}
		}
		if len(dirs) == 1 {
			logf("no active-flavor file; defaulting to the only flavor %q", dirs[0])
			return dirs[0]
		}
	}
	fatalf("no active flavor configured (%s missing) and not exactly one flavor under %s", activeFlavorFile, flavorsRoot)
	return ""
}

// reapOrphansWhile is PID 1's orphan reaper for long pre-flavor stages such as
// the OOBE. The OOBE's own exit status must remain waitable for cmd.Wait, so
// peek with WNOWAIT and stop as soon as that direct child changes state; reap
// every other child (double-forked helpers reparented to PID 1).
func reapOrphansWhile(keepPID int, stop <-chan struct{}) {
	for {
		select {
		case <-stop:
			return
		default:
		}
		var ws syscall.WaitStatus
		pid, err := syscall.Wait4(-1, &ws, syscall.WNOHANG|syscall.WNOWAIT, nil)
		switch {
		case err == syscall.EINTR:
			continue
		case err == syscall.ECHILD:
			return
		case err != nil:
			time.Sleep(250 * time.Millisecond)
			continue
		}
		if pid == 0 {
			select {
			case <-stop:
				return
			case <-time.After(250 * time.Millisecond):
			}
			continue
		}
		if pid == keepPID {
			return // cmd.Wait owns this one
		}
		// The child has already changed state, so this cannot block.
		_, _ = syscall.Wait4(pid, &ws, 0, nil)
	}
}

// unmountStaleFlavorMounts detaches pseudo-filesystems left mounted under a
// flavor root by an earlier manual chroot. A stale /proc bind is especially
// dangerous: on the namespace path the flavor's init would inherit the base's
// procfs, see the wrong PIDs, and can exit before it ever boots. MNT_DETACH
// tears down submounts (/dev/pts, /dev/shm, ...) as well.
func unmountStaleFlavorMounts(root string) error {
	for _, rel := range []string{"proc", "sys", "dev/pts", "dev/shm", "dev", "run"} {
		target := filepath.Join(root, rel)
		if !isMountpoint(target) {
			continue
		}
		if err := syscall.Unmount(target, syscall.MNT_DETACH); err != nil {
			return fmt.Errorf("unmount stale %s: %w", target, err)
		}
		logf("unmounted stale flavor mount %s", target)
	}
	return nil
}

// stageFlavorRoot bind-mounts the base-owned trees plus /dev and /run into the
// flavor root. /proc and /sys are bound only on the chroot path; the namespace
// path mounts them fresh inside the namespace (a fresh /proc is REQUIRED there
// so the flavor's init sees the namespace's PIDs).
func stageFlavorRoot(root string, useNS bool) error {
	if err := unmountStaleFlavorMounts(root); err != nil {
		return err
	}
	bind := func(src, dst string) error {
		if err := os.MkdirAll(dst, 0o755); err != nil {
			return fmt.Errorf("mkdir %s: %w", dst, err)
		}
		if isMountpoint(dst) {
			return nil
		}
		if err := syscall.Mount(src, dst, "", syscall.MS_BIND|syscall.MS_REC, ""); err != nil {
			return fmt.Errorf("bind %s -> %s: %w", src, dst, err)
		}
		return nil
	}
	for _, t := range baseOwnedTrees {
		if !isDir(t) {
			continue
		}
		if err := bind(t, filepath.Join(root, t)); err != nil {
			return err
		}
	}
	if err := bind("/dev", filepath.Join(root, "dev")); err != nil {
		return err
	}
	if err := bind("/run", filepath.Join(root, "run")); err != nil {
		return err
	}
	if !useNS {
		// Plain chroot shares the host pidns, so reuse the host /proc /sys.
		if err := bind("/proc", filepath.Join(root, "proc")); err != nil {
			return err
		}
		if err := bind("/sys", filepath.Join(root, "sys")); err != nil {
			return err
		}
	} else {
		// Make sure the mount points exist for the in-namespace mounts.
		_ = os.MkdirAll(filepath.Join(root, "proc"), 0o755)
		_ = os.MkdirAll(filepath.Join(root, "sys"), 0o755)
	}
	return nil
}

// stageDeviceOverlay mounts the base-owned device overlay under /run, before
// stageFlavorRoot binds /run into the guest. The mount is recursive so the
// overlay rides along with that bind; the read-only remount keeps the guest
// from editing base-owned device files.
func stageDeviceOverlay() error {
	if !isDir(deviceOverlaySrc) {
		return nil
	}
	if err := os.MkdirAll(deviceOverlayRun, 0o755); err != nil {
		return fmt.Errorf("mkdir %s: %w", deviceOverlayRun, err)
	}
	if isMountpoint(deviceOverlayRun) {
		return nil
	}
	if err := syscall.Mount(deviceOverlaySrc, deviceOverlayRun, "", syscall.MS_BIND|syscall.MS_REC, ""); err != nil {
		return fmt.Errorf("bind %s -> %s: %w", deviceOverlaySrc, deviceOverlayRun, err)
	}
	if err := syscall.Mount("", deviceOverlayRun, "", syscall.MS_REMOUNT|syscall.MS_BIND|syscall.MS_RDONLY, ""); err != nil {
		logf("device overlay: read-only remount failed (continuing writable): %v", err)
	}
	logf("device overlay: mounted %s at %s", deviceOverlaySrc, deviceOverlayRun)
	return nil
}

// projectDeviceOverlay links every regular file from the base-owned device
// overlay into the active flavor root. Symlinks (not copies) keep the guest
// current when the base package is upgraded. Existing flavor-owned files are
// never overwritten: a distro package that ships the same path wins. A
// manifest under /var/lib/peacock records the links we own, so files removed
// from the overlay are cleaned up on the next boot.
func projectDeviceOverlay(root string) {
	manifestRel := filepath.Join("var", "lib", "peacock", "device-overlay.list")
	var managed []string
	if manifestPath, ok := safeFlavorPath(root, manifestRel, false); ok {
		managed = readDeviceOverlayManifest(manifestPath)
	}

	// Drop links from the previous boot first. Only remove a path if it is
	// still a symlink into our overlay; a distro package may have replaced it.
	for _, rel := range managed {
		p, ok := safeFlavorPath(root, rel, false)
		if !ok || !isDeviceOverlayLink(p) {
			continue
		}
		if err := os.Remove(p); err != nil {
			logf("device overlay: remove stale %s: %v", p, err)
		}
	}

	// No overlay (device package removed, or the bind mount failed): the old
	// links are dangling, so clear the manifest and leave nothing behind.
	if !isDir(deviceOverlayRun) {
		if manifestPath, ok := safeFlavorPath(root, manifestRel, true); ok {
			writeDeviceOverlayManifest(manifestPath, nil)
		}
		return
	}

	var next []string
	_ = filepath.WalkDir(deviceOverlayRun, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			logf("device overlay: walk %s: %v", path, err)
			return nil
		}
		if d.IsDir() {
			return nil
		}
		rel, err := filepath.Rel(deviceOverlayRun, path)
		if err != nil || !safeOverlayRel(rel) {
			logf("device overlay: skip unsafe path %q", path)
			return nil
		}
		if rel == manifestRel {
			logf("device overlay: refusing to project the manifest path %s", rel)
			return nil
		}
		if !d.Type().IsRegular() {
			logf("device overlay: skip non-regular %s", path)
			return nil
		}
		dst, ok := safeFlavorPath(root, rel, true)
		if !ok {
			return nil
		}
		target := filepath.Join(deviceOverlayRun, rel)
		if fi, err := os.Lstat(dst); err == nil {
			if fi.Mode()&os.ModeSymlink != 0 {
				if cur, _ := os.Readlink(dst); cur == target {
					next = append(next, rel)
					return nil
				}
			}
			logf("device overlay: %s already exists in the flavor; leaving it alone", dst)
			return nil
		}
		if err := os.Symlink(target, dst); err != nil {
			logf("device overlay: link %s -> %s: %v", dst, target, err)
			return nil
		}
		next = append(next, rel)
		return nil
	})

	manifestPath, ok := safeFlavorPath(root, manifestRel, true)
	if !ok {
		logf("device overlay: projected %d file(s); manifest path unavailable", len(next))
		return
	}
	writeDeviceOverlayManifest(manifestPath, next)
	logf("device overlay: projected %d file(s) into %s", len(next), root)
}

// safeOverlayRel rejects absolute paths and paths that escape their root.
func safeOverlayRel(rel string) bool {
	if rel == "" || filepath.IsAbs(rel) {
		return false
	}
	clean := filepath.Clean(rel)
	return clean != "." && clean != ".." &&
		!strings.HasPrefix(clean, ".."+string(os.PathSeparator))
}

// ensureFlavorDir creates dir inside root only after confirming that its
// deepest existing ancestor resolves inside the flavor. Checking before
// MkdirAll matters: an absolute symlink in the guest (e.g. /etc/udev ->
// /somewhere) would otherwise make MkdirAll create directories in the base or
// host root.
func ensureFlavorDir(rootReal, dir string) error {
	existing := dir
	for {
		if _, err := os.Lstat(existing); err == nil {
			break
		}
		parent := filepath.Dir(existing)
		if parent == existing {
			return fmt.Errorf("no existing ancestor for %s", dir)
		}
		existing = parent
	}
	existingReal, err := filepath.EvalSymlinks(existing)
	if err != nil {
		return err
	}
	inside, err := filepath.Rel(rootReal, existingReal)
	if err != nil || inside == ".." || strings.HasPrefix(inside, ".."+string(os.PathSeparator)) {
		return fmt.Errorf("%s resolves outside the flavor root", existing)
	}
	return os.MkdirAll(dir, 0o755)
}

// safeFlavorPath resolves rel inside root and refuses to write through a
// symlink that leaves the flavor root. The check runs on the parent directory
// after resolving symlinks, so a distro's usr-merged /etc symlinks still work
// while an absolute symlink into the base (or the host) is rejected.
func safeFlavorPath(root, rel string, create bool) (string, bool) {
	if !safeOverlayRel(rel) {
		return "", false
	}
	rootReal, err := filepath.EvalSymlinks(root)
	if err != nil {
		return "", false
	}
	dst := filepath.Join(rootReal, rel)
	parent := filepath.Dir(dst)
	if create {
		if err := ensureFlavorDir(rootReal, parent); err != nil {
			logf("device overlay: mkdir %s: %v", parent, err)
			return "", false
		}
	}
	parentReal, err := filepath.EvalSymlinks(parent)
	if err != nil {
		return "", false
	}
	inside, err := filepath.Rel(rootReal, parentReal)
	if err != nil || inside == ".." || strings.HasPrefix(inside, ".."+string(os.PathSeparator)) {
		logf("device overlay: refusing path outside the flavor: %s", dst)
		return "", false
	}
	return dst, true
}

// isDeviceOverlayLink reports whether p is a symlink into the device overlay.
func isDeviceOverlayLink(p string) bool {
	target, err := os.Readlink(p)
	if err != nil {
		return false
	}
	return target == deviceOverlayRun ||
		strings.HasPrefix(target, deviceOverlayRun+string(os.PathSeparator))
}

func readDeviceOverlayManifest(path string) []string {
	fi, err := os.Lstat(path)
	if err != nil || !fi.Mode().IsRegular() {
		return nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var rels []string
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if safeOverlayRel(line) {
			rels = append(rels, line)
		}
	}
	return rels
}

func writeDeviceOverlayManifest(path string, rels []string) {
	sort.Strings(rels)
	data := []byte(strings.Join(rels, "\n"))
	if len(rels) > 0 {
		data = append(data, '\n')
	}
	tmp := path + ".tmp"
	_ = os.Remove(tmp)
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		logf("device overlay: create manifest %s: %v", tmp, err)
		return
	}
	if _, err := f.Write(data); err != nil {
		logf("device overlay: write manifest %s: %v", tmp, err)
		_ = f.Close()
		_ = os.Remove(tmp)
		return
	}
	if err := f.Close(); err != nil {
		logf("device overlay: close manifest %s: %v", tmp, err)
		_ = os.Remove(tmp)
		return
	}
	if err := os.Rename(tmp, path); err != nil {
		logf("device overlay: replace manifest %s: %v", path, err)
		_ = os.Remove(tmp)
	}
}

func flavorInitPath(root string) string {
	for _, c := range []string{"/sbin/init", "/usr/lib/systemd/systemd", "/lib/systemd/systemd", "/init", "/bin/sh"} {
		if isExec(filepath.Join(root, c)) {
			return c
		}
	}
	return "/sbin/init"
}

// flavorProfile is how to bring up a flavor's init in its namespace — it differs
// per init system, so peacock-init dispatches on what the flavor ships rather
// than assuming one (e.g. systemd). preExec runs post-pivot with the FLAVOR's
// own tools, just before exec'ing initPath.
type flavorProfile struct {
	initPath string // init binary inside the flavor (post-pivot path)
	cgroupNS bool   // give the flavor its own cgroup namespace
	systemd  bool   // systemd reads PID 1's argv (not /proc/cmdline) in a container
	preExec  string // shell to run post-pivot before exec (API-filesystem mounts)
}

// flavorInitProfile selects the entry profile for the init system the flavor
// ships:
//   - systemd: mounts its own API filesystems (/proc /sys /dev + cgroup2) and
//     needs a cgroup namespace it owns; pre-mount nothing. It skips /run
//     because stageFlavorRoot already bind-mounted it, so /run/peacock (the
//     broker socket and flavor-ready marker) stays visible.
//   - openrc / sysvinit: its boot scripts expect /proc + /sys already mounted,
//     and it doesn't need a cgroup namespace.
//
// New init systems get a new case here, not changes to the entry mechanics.
func flavorInitProfile(root string) flavorProfile {
	if isExec(filepath.Join(root, "usr/lib/systemd/systemd")) ||
		isExec(filepath.Join(root, "lib/systemd/systemd")) {
		return flavorProfile{initPath: "/sbin/init", cgroupNS: true, systemd: true, preExec: ""}
	}
	pre := "mount -t proc proc /proc 2>/dev/null; mount -t sysfs sys /sys 2>/dev/null; "
	for _, c := range []string{"/sbin/openrc-init", "/sbin/init", "/usr/bin/openrc-init"} {
		if isExec(filepath.Join(root, c)) {
			return flavorProfile{initPath: c, cgroupNS: false, preExec: pre}
		}
	}
	return flavorProfile{initPath: "/sbin/init", cgroupNS: false, preExec: pre}
}

// systemdUnitFromCmdline returns the unit requested with systemd.unit= on the
// real kernel command line, or "" when there is none. Only characters valid in
// a unit name are accepted: the value is spliced into a shell command when the
// flavor is entered through pivot_root.
func systemdUnitFromCmdline(cmdline string) string {
	for _, field := range strings.Fields(cmdline) {
		unit, ok := strings.CutPrefix(field, "systemd.unit=")
		if !ok || unit == "" {
			continue
		}
		for _, r := range unit {
			switch {
			case r >= 'a' && r <= 'z':
			case r >= 'A' && r <= 'Z':
			case r >= '0' && r <= '9':
			case r == '-', r == '_', r == '.', r == '@', r == ':':
			default:
				return ""
			}
		}
		return unit
	}
	return ""
}

// kernelSystemdUnit reads the unit from the base's /proc/cmdline. A flavor's
// systemd runs in a container namespace, where systemd treats PID 1's argv as
// its command line; without forwarding --unit= the staged boot target is
// silently ignored and the flavor falls back to its default.target.
func kernelSystemdUnit() string {
	b, err := os.ReadFile("/proc/cmdline")
	if err != nil {
		return ""
	}
	return systemdUnitFromCmdline(string(b))
}

// startFlavor launches the flavor's own init. On the namespace path the child
// is PID 1 of a fresh PID+mount namespace (CLONE_NEWPID|CLONE_NEWNS) chrooted
// into the flavor; a tiny /bin/sh mounts a fresh /proc + /sys before exec'ing
// the flavor init. On the chroot fallback it's just a chrooted child.
func startFlavor(root, initPath string, useNS bool) (*exec.Cmd, error) {
	env := childEnv
	prof := flavorInitProfile(root)
	unitArg := ""
	if prof.systemd {
		if unit := kernelSystemdUnit(); unit != "" {
			unitArg = "--unit=" + unit
			logf("forwarding %s to flavor systemd (container cmdline)", unitArg)
		}
	}
	var cmd *exec.Cmd
	if useNS {
		// Enter the flavor as PID 1 of a fresh namespace via pivot_root (NOT
		// chroot): an init's own sandboxing needs / to be a REAL mount point.
		// systemd in particular runs generators behind `mount --make-rslave /`,
		// which returns EINVAL on a chroot dir (not a mountpoint) — so systemd
		// exits before it can boot. pivot_root makes the flavor the real root
		// mount. Pre-pivot ops use the base's busybox; once pivoted, the flavor's
		// own init + tools take over. Per-init specifics (cgroup namespace, which
		// API filesystems to pre-mount) come from the profile.
		clone := syscall.CLONE_NEWPID | syscall.CLONE_NEWNS
		if prof.cgroupNS {
			clone |= cloneNewCgroup
		}
		// --rbind (recursive) so the base-owned sub-binds stageFlavorRoot set up
		// (/apps /compat /data /dev /run) come along into the pivoted root — a
		// plain --bind would shadow them with the flavor's empty dirs, and the
		// flavor-ready signal (/run/peacock/flavor-ready) would never reach the
		// base, timing the flavor out.
		initExec := prof.initPath
		if unitArg != "" {
			initExec += " " + unitArg
		}
		script := "busybox mount --make-rslave / 2>/dev/null; " +
			// A stale procfs/sysfs inherited from a manual chroot (or left by a
			// crashed OOBE) would hide the fresh mounts the flavor init makes and
			// feed it the base's PIDs. Detach them before carrying the rbind
			// across pivot_root; /dev and /run are ours and stay.
			"busybox umount -l " + root + "/proc 2>/dev/null; " +
			"busybox umount -l " + root + "/sys 2>/dev/null; " +
			"busybox mount --rbind " + root + " " + root + " 2>/dev/null; " +
			"cd " + root + " && busybox mkdir -p oldroot && busybox pivot_root . oldroot || exit 71; " +
			"cd / ; busybox umount -l /oldroot 2>/dev/null || umount -l /oldroot 2>/dev/null; " +
			"busybox rmdir /oldroot 2>/dev/null || rmdir /oldroot 2>/dev/null; " +
			prof.preExec +
			"exec " + initExec
		cmd = exec.Command("/bin/sh", "-c", script)
		cmd.SysProcAttr = &syscall.SysProcAttr{
			Cloneflags: uintptr(clone),
			// Detach from the base's session, but do NOT hand the flavor init a
			// controlling terminal. If the flavor's systemd owns the active VT,
			// SDDM's helper cannot claim it (`TIOCSCTTY` fails with EPERM because
			// the tty already belongs to systemd's session) and the greeter dies.
			// The console fds below still reach the same device; systemd just
			// doesn't own the VT, so getty/SDDM can take it normally.
			Setsid: true,
		}
	} else {
		args := []string(nil)
		if unitArg != "" {
			args = append(args, unitArg)
		}
		cmd = exec.Command(initPath, args...)
		// Same reasoning as the namespace path: a fresh session without a
		// controlling terminal, so the flavor's display manager can claim the VT.
		cmd.SysProcAttr = &syscall.SysProcAttr{Chroot: root, Setsid: true}
	}
	cmd.Dir = "/"
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	// Mirror the flavor init's stderr into /dev/kmsg (in addition to the console)
	// so early failures land in dmesg and survive a fall-back to recovery. Keep
	// stdout on the real console so systemd's tty/console handling is unchanged.
	if kmsgW != nil {
		cmd.Stderr = io.MultiWriter(os.Stderr, kmsgW)
	} else {
		cmd.Stderr = os.Stderr
	}
	cmd.Env = env
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return cmd, nil
}

// supervise is the PID 1 loop. It reaps every child (WNOHANG), watches for the
// flavor's boot-ready signal vs a timeout, and returns when the flavor fails:
// outcomeCrash when its init exits abnormally, outcomeReboot/outcomePoweroff
// for a clean shutdown, outcomeTimeout when it never signals ready. The second
// return is the pid to kill on timeout (0 when already dead).
func supervise(flavorPID, agentPID int) (outcome, int) {
	logf("flavor init running as pid %d; supervising (boot timeout %s)", flavorPID, bootTimeout)
	deadline := time.Now().Add(bootTimeout)
	booted := false
	for {
		if !booted {
			if _, err := os.Stat(readyFile); err == nil {
				booted = true
				if splash.desktop != "" && splash.desktop != "none" {
					splash.status("Starting " + splash.desktop)
				} else {
					splash.status("Starting the login screen")
				}
				logf("flavor signaled ready; booted OK")
			} else if time.Now().After(deadline) {
				logf("flavor did not signal ready within %s", bootTimeout)
				return outcomeTimeout, flavorPID
			}
		}
		splash.check(booted, time.Now().After(deadline))
		var ws syscall.WaitStatus
		pid, err := syscall.Wait4(-1, &ws, syscall.WNOHANG, nil)
		switch {
		case err == syscall.EINTR:
			continue
		case err == syscall.ECHILD:
			logf("no children remain")
			return outcomeCrash, 0
		case err != nil:
			logf("wait4: %v", err)
			time.Sleep(time.Second)
			continue
		}
		if pid == 0 {
			// Nothing changed state; idle briefly so we re-check ready/timeout.
			if splash.process != nil {
				time.Sleep(25 * time.Millisecond)
			} else {
				time.Sleep(500 * time.Millisecond)
			}
			continue
		}
		if splash.process != nil && pid == splash.process.Pid {
			splash.released()
			continue
		}
		if pid == agentPID {
			logf("ftr-agent (pid %d) exited; restarting", pid)
			// If the agent cannot start (e.g. bind failure), avoid a hot
			// restart loop while still recovering from transient exits.
			time.Sleep(agentRestartDelay)
			agentPID = startAgent()
			continue
		}
		if pid == flavorPID {
			logf("flavor init (pid %d) exited: %s", pid, statusString(ws))
			// A flavor init that shut down cleanly is an intentional action, not a
			// crash. In a PID namespace the kernel turns the flavor init's reboot()
			// into a SIGNAL to that init: SIGINT for poweroff/halt, SIGHUP for
			// reboot. Some inits instead exit cleanly (systemd container: 0 =
			// poweroff, 133 = reboot). Everything else (other signals, exit before
			// ready) is a crash -> recovery.
			if ws.Signaled() {
				switch ws.Signal() {
				case syscall.SIGINT:
					return outcomePoweroff, 0
				case syscall.SIGHUP:
					return outcomeReboot, 0
				}
			} else if ws.Exited() {
				switch ws.ExitStatus() {
				case systemdExitReboot:
					return outcomeReboot, 0
				case 0:
					return outcomePoweroff, 0
				}
			}
			return outcomeCrash, 0
		}
		// Reaped a host-level orphan; keep going (PID 1 duty).
	}
}

// enterRecovery stops a hung flavor, then finds + mounts the existing
// PRP_ROOTFS partition and enters it as the recovery environment — no reboot,
// no hard reset. Falls back to the base emergency shell when PRP is absent.
func enterRecovery(killPID int, reason outcome, flavor string) {
	if killPID > 0 {
		logf("stopping flavor namespace (pid %d)", killPID)
		_ = syscall.Kill(killPID, syscall.SIGKILL)
		time.Sleep(time.Second)
	}
	// PRP recovery brings up its own Wi-Fi; release wlan0 first so its
	// supplicant/DHCP do not fight the base daemon's. Stop the clock daemon
	// too: recovery owns the network and the clock from here.
	stopNTPDaemon()
	stopNetDaemon()

	dev := findPRPRootfs()
	if dev == "" {
		logf("PRP_ROOTFS partition not found")
		haltLoud("no recovery partition")
		return
	}
	if err := os.MkdirAll(recoveryMount, 0o755); err != nil {
		logf("mkdir %s: %v", recoveryMount, err)
		haltLoud("recovery setup failed")
		return
	}
	// Mount READ-WRITE: PRP's recovery init writes a runtime into the rootfs
	// (/etc/passwd via ensure_minimal_users, /tmp, /run) and we must be able to
	// create the /dev /proc /sys /run mountpoints below (the overlay doesn't ship
	// them). A read-only mount fails both ("Read-only file system" + the binds
	// have no mountpoint -> "/dev/kmsg: nonexistent directory").
	mounted := false
	for _, fs := range []string{"ext4", "ext3", "ext2"} {
		if err := syscall.Mount(dev, recoveryMount, fs, 0, ""); err == nil {
			mounted = true
			break
		}
	}
	if !mounted {
		logf("failed to mount PRP_ROOTFS (%s)", dev)
		haltLoud("recovery mount failed")
		return
	}
	logf("mounted PRP_ROOTFS (%s) at %s; entering recovery", dev, recoveryMount)

	for _, m := range []struct{ src, target, fstype string }{
		{"/dev", "dev", ""},
		{"proc", "proc", "proc"},
		{"sysfs", "sys", "sysfs"},
		{"/run", "run", ""},
	} {
		dst := filepath.Join(recoveryMount, m.target)
		_ = os.MkdirAll(dst, 0o755)
		if m.fstype == "" {
			_ = syscall.Mount(m.src, dst, "", syscall.MS_BIND|syscall.MS_REC, "")
		} else {
			_ = syscall.Mount(m.src, dst, m.fstype, 0, "")
		}
	}

	// PRP_ROOTFS is an OVERLAY (toolbox + the LVGL prp-gui), not a bootable
	// rootfs — no /sbin/init. The proper recovery entry point is owned by PRP
	// (prp-recovery-enter), which runs PRP's real recovery session (framebuffer
	// bring-up, GUI, services) — peacock-init does NOT re-implement it. Fall
	// back to a busybox toolbox shell when that entry isn't present. Note:
	// /bin/sh there is an ABSOLUTE symlink to /sbin/busybox, unresolvable from
	// outside the chroot, so probe the real busybox binary.
	if entry := firstExec(recoveryMount, "/usr/bin/prp-recovery-enter", "/sbin/prp-recovery-enter", "/init"); entry != "" {
		logf("recovery entry: %s (PRP recovery session)", entry)
		splash.failure(reason, flavor)
		runRecoveryCmd(recoveryMount, entry)
		return
	}
	if bb := firstExec(recoveryMount, "/sbin/busybox", "/bin/busybox", "/usr/bin/busybox"); bb != "" {
		logf("recovery entry: %s sh (no prp-recovery-enter; toolbox shell)", bb)
		splash.failure(reason, flavor)
		runRecoveryCmd(recoveryMount, bb, "sh")
		return
	}
	if entry := firstExec(recoveryMount, "/sbin/init", "/bin/sh", "/bin/bash"); entry != "" {
		splash.failure(reason, flavor)
		runRecoveryCmd(recoveryMount, entry)
		return
	}
	logf("recovery: no usable entry point in PRP_ROOTFS")
}

// runRecoveryCmd execs a recovery entry chrooted into the PRP_ROOTFS mount.
func runRecoveryCmd(root, name string, args ...string) {
	cmd := exec.Command(name, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Chroot: root, Setctty: true, Setsid: true}
	cmd.Dir = "/"
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "TERM=linux", "HOME=/root", "PEACOCK_RECOVERY=1"}
	if err := cmd.Run(); err != nil {
		logf("recovery entry exited: %v", err)
	}
}

// firstExec returns the first of paths (relative to root) that is an executable
// regular file, or "".
func firstExec(root string, paths ...string) string {
	for _, p := range paths {
		if isExec(filepath.Join(root, p)) {
			return p
		}
	}
	return ""
}

// findPRPRootfs locates the PRP recovery rootfs. PRP_ROOTFS is NOT always a
// top-level partition with a blkid-visible label: on daisy it lives on the
// inactive A/B boot slot (boot_b), and a monolithic build can nest it as a
// subpartition of the recovery partition. So, like PRP's own find_prp_rootfs_dev,
// we match the ext volume label read straight from each device's superblock —
// that finds it wherever it sits — and as a fallback expose the recovery
// partition's subpartitions before re-scanning.
func findPRPRootfs() string {
	for _, dev := range candidateBlockDevices() {
		if extLabel(dev) == prpLabel {
			return dev
		}
	}
	// Secondary signals (some userspaces surface the label via blkid/findfs).
	if out, err := exec.Command("blkid").Output(); err == nil {
		for _, line := range strings.Split(string(out), "\n") {
			if strings.Contains(line, `LABEL="`+prpLabel+`"`) {
				if i := strings.IndexByte(line, ':'); i > 0 {
					return strings.TrimSpace(line[:i])
				}
			}
		}
	}
	if out, err := exec.Command("findfs", "LABEL="+prpLabel).Output(); err == nil {
		if dev := strings.TrimSpace(string(out)); dev != "" {
			return dev
		}
	}
	// Monolithic builds nest PRP_ROOTFS as a subpartition of recovery; expose
	// it on a partitioned loop, then re-scan superblock labels.
	return probeRecoverySubpart()
}

// candidateBlockDevices enumerates block devices PRP_ROOTFS might live on,
// deduped by their resolved path. Covers eMMC partitions, by-name aliases
// (incl. the inactive boot slot), SD/NVMe, and exposed loop subpartitions.
func candidateBlockDevices() []string {
	var devs []string
	seen := map[string]bool{}
	for _, p := range []string{
		"/dev/mmcblk*p*", "/dev/block/mmcblk*p*",
		"/dev/block/by-name/*", "/dev/block/bootdevice/by-name/*",
		"/dev/sd*", "/dev/nvme*p*", "/dev/loop*p*",
	} {
		matches, _ := filepath.Glob(p)
		for _, m := range matches {
			real := m
			if r, err := filepath.EvalSymlinks(m); err == nil {
				real = r
			}
			if seen[real] {
				continue
			}
			fi, err := os.Stat(m)
			if err != nil || fi.Mode()&os.ModeDevice == 0 || fi.Mode()&os.ModeCharDevice != 0 {
				continue
			}
			seen[real] = true
			devs = append(devs, m)
		}
	}
	return devs
}

// extLabel returns the ext2/3/4 volume label of dev (read straight from the
// superblock: magic 0xEF53 at offset 1080, s_volume_name at 1144, 16 bytes),
// or "" if dev isn't an ext filesystem.
func extLabel(dev string) string {
	f, err := os.Open(dev)
	if err != nil {
		return ""
	}
	defer f.Close()
	magic := make([]byte, 2)
	if _, err := f.ReadAt(magic, 1080); err != nil || magic[0] != 0x53 || magic[1] != 0xEF {
		return ""
	}
	buf := make([]byte, 16)
	if _, err := f.ReadAt(buf, 1144); err != nil {
		return ""
	}
	return string(bytes.TrimRight(buf, "\x00"))
}

// probeRecoverySubpart handles the monolithic layout where PRP_ROOTFS is nested
// inside the recovery partition: expose its subpartitions on a partitioned loop
// device and re-scan superblock labels. Best-effort — needs `losetup -P`.
func probeRecoverySubpart() string {
	rec := recoveryDevice()
	if rec == "" {
		return ""
	}
	out, err := exec.Command("losetup", "-fP", "--show", rec).Output()
	if err != nil {
		logf("recovery subpart: cannot expose nested PRP_ROOTFS (losetup -P: %v)", err)
		return ""
	}
	loop := strings.TrimSpace(string(out))
	subs, _ := filepath.Glob(loop + "p*")
	for _, s := range subs {
		if extLabel(s) == prpLabel {
			return s
		}
	}
	_ = exec.Command("losetup", "-d", loop).Run()
	return ""
}

// recoveryDevice finds the recovery partition by its by-name alias or PARTNAME.
func recoveryDevice() string {
	for _, p := range []string{
		"/dev/block/by-name/recovery", "/dev/block/bootdevice/by-name/recovery",
	} {
		if _, err := os.Stat(p); err == nil {
			return p
		}
	}
	uevents, _ := filepath.Glob("/sys/class/block/*/uevent")
	for _, ue := range uevents {
		data, err := os.ReadFile(ue)
		if err != nil {
			continue
		}
		if strings.Contains(string(data), "PARTNAME=recovery\n") {
			dev := "/dev/" + filepath.Base(filepath.Dir(ue))
			if _, err := os.Stat(dev); err == nil {
				return dev
			}
		}
	}
	return ""
}

// haltLoud keeps PID 1 alive (returning would panic the kernel) and offers an
// emergency shell. Last resort when recovery is unavailable.
func haltLoud(reason string) {
	splash.stop()
	logf("HALT: %s — emergency shell (/bin/sh)", reason)
	if isExec("/bin/sh") {
		sh := exec.Command("/bin/sh")
		sh.SysProcAttr = &syscall.SysProcAttr{Setctty: true, Setsid: true}
		sh.Stdin, sh.Stdout, sh.Stderr = os.Stdin, os.Stdout, os.Stderr
		_ = sh.Run()
	}
	for {
		time.Sleep(time.Hour)
	}
}

func fatalf(format string, a ...interface{}) {
	logf("FATAL: "+format, a...)
	haltLoud("fatal")
}

func isMountpoint(path string) bool {
	var st, pst syscall.Stat_t
	if err := syscall.Lstat(path, &st); err != nil {
		return false
	}
	if err := syscall.Lstat(filepath.Dir(path), &pst); err != nil {
		return false
	}
	return st.Dev != pst.Dev
}

func isDir(path string) bool {
	fi, err := os.Stat(path)
	return err == nil && fi.IsDir()
}

func isExec(path string) bool {
	fi, err := os.Stat(path)
	return err == nil && !fi.IsDir() && fi.Mode()&0o111 != 0
}

func statusString(ws syscall.WaitStatus) string {
	switch {
	case ws.Exited():
		return fmt.Sprintf("exit %d", ws.ExitStatus())
	case ws.Signaled():
		return fmt.Sprintf("signal %s", ws.Signal())
	default:
		return "unknown"
	}
}
