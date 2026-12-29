package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func mkExec(t *testing.T, path string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
}

func TestEntryMode(t *testing.T) {
	if got := entryMode(true); got != "PID+mount namespace" {
		t.Errorf("entryMode(true) = %q", got)
	}
	if got := entryMode(false); got != "chroot" {
		t.Errorf("entryMode(false) = %q", got)
	}
}

func TestOutcomeString(t *testing.T) {
	if got := outcomeCrash.String(); got != "init crashed" {
		t.Errorf("outcomeCrash.String() = %q", got)
	}
	if got := outcomeTimeout.String(); got != "boot timeout" {
		t.Errorf("outcomeTimeout.String() = %q", got)
	}
	if got := outcomeReboot.String(); got != "reboot requested" {
		t.Errorf("outcomeReboot.String() = %q", got)
	}
	if got := outcomePoweroff.String(); got != "powered off" {
		t.Errorf("outcomePoweroff.String() = %q", got)
	}
}

// flavorInitPath picks the flavor's init binary by precedence; getting this
// wrong = the base execs the wrong thing as the flavor's PID 1.
func TestFlavorInitPath(t *testing.T) {
	cases := []struct{ name, mk, want string }{
		{"sbin/init", "/sbin/init", "/sbin/init"},
		{"systemd", "/usr/lib/systemd/systemd", "/usr/lib/systemd/systemd"},
		{"lib systemd", "/lib/systemd/systemd", "/lib/systemd/systemd"},
		{"sh fallback", "/bin/sh", "/bin/sh"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			mkExec(t, filepath.Join(root, tc.mk))
			if got := flavorInitPath(root); got != tc.want {
				t.Errorf("flavorInitPath = %q, want %q", got, tc.want)
			}
		})
	}
	t.Run("sbin/init beats systemd", func(t *testing.T) {
		root := t.TempDir()
		mkExec(t, filepath.Join(root, "/usr/lib/systemd/systemd"))
		mkExec(t, filepath.Join(root, "/sbin/init"))
		if got := flavorInitPath(root); got != "/sbin/init" {
			t.Errorf("flavorInitPath = %q, want /sbin/init (precedence)", got)
		}
	})
	t.Run("none -> /sbin/init fallback", func(t *testing.T) {
		if got := flavorInitPath(t.TempDir()); got != "/sbin/init" {
			t.Errorf("flavorInitPath(empty) = %q, want /sbin/init", got)
		}
	})
}

func TestFirstExec(t *testing.T) {
	root := t.TempDir()
	mkExec(t, filepath.Join(root, "/usr/bin/b"))
	if got := firstExec(root, "/usr/bin/a", "/usr/bin/b", "/usr/bin/c"); got != "/usr/bin/b" {
		t.Errorf("firstExec = %q, want /usr/bin/b", got)
	}
	if got := firstExec(root, "/usr/bin/x", "/usr/bin/y"); got != "" {
		t.Errorf("firstExec(none) = %q, want \"\"", got)
	}
}

func TestIsExecIsDir(t *testing.T) {
	root := t.TempDir()
	mkExec(t, filepath.Join(root, "tool"))
	if err := os.WriteFile(filepath.Join(root, "plain"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if !isExec(filepath.Join(root, "tool")) {
		t.Error("isExec(executable) = false")
	}
	if isExec(filepath.Join(root, "plain")) {
		t.Error("isExec(non-executable) = true")
	}
	if isExec(root) {
		t.Error("isExec(dir) = true")
	}
	if !isDir(root) {
		t.Error("isDir(dir) = false")
	}
	if isDir(filepath.Join(root, "tool")) {
		t.Error("isDir(file) = true")
	}
}

// extLabel reads the ext volume label straight from the superblock — the
// recovery-rootfs discovery (PRP_ROOTFS) depends on it matching PRP's own probe.
func TestExtLabel(t *testing.T) {
	dir := t.TempDir()

	good := filepath.Join(dir, "good.img")
	buf := make([]byte, 2048)
	buf[1080], buf[1081] = 0x53, 0xEF // ext superblock magic (0xEF53, LE)
	copy(buf[1144:], []byte("PRP_ROOTFS"))
	if err := os.WriteFile(good, buf, 0o644); err != nil {
		t.Fatal(err)
	}
	if got := extLabel(good); got != "PRP_ROOTFS" {
		t.Errorf("extLabel(good) = %q, want PRP_ROOTFS", got)
	}

	bad := filepath.Join(dir, "bad.img")
	b2 := make([]byte, 2048) // no magic
	copy(b2[1144:], []byte("PRP_ROOTFS"))
	if err := os.WriteFile(bad, b2, 0o644); err != nil {
		t.Fatal(err)
	}
	if got := extLabel(bad); got != "" {
		t.Errorf("extLabel(bad magic) = %q, want \"\"", got)
	}

	if got := extLabel(filepath.Join(dir, "missing.img")); got != "" {
		t.Errorf("extLabel(missing) = %q, want \"\"", got)
	}
}

func TestStatusString(t *testing.T) {
	if got := statusString(syscall.WaitStatus(5 << 8)); got != "exit 5" {
		t.Errorf("statusString(exit 5) = %q", got)
	}
	if got := statusString(syscall.WaitStatus(int(syscall.SIGKILL))); !strings.HasPrefix(got, "signal") {
		t.Errorf("statusString(SIGKILL) = %q, want signal …", got)
	}
}

func TestActiveFlavor(t *testing.T) {
	saveAF, saveFR := activeFlavorFile, flavorsRoot
	defer func() { activeFlavorFile, flavorsRoot = saveAF, saveFR }()

	t.Run("reads active-flavor file (trimmed)", func(t *testing.T) {
		tmp := t.TempDir()
		activeFlavorFile = filepath.Join(tmp, "active-flavor")
		flavorsRoot = filepath.Join(tmp, "flavors")
		if err := os.WriteFile(activeFlavorFile, []byte("  arch\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if got := activeFlavor(); got != "arch" {
			t.Errorf("activeFlavor() = %q, want arch", got)
		}
	})

	t.Run("no file, exactly one flavor -> default to it", func(t *testing.T) {
		tmp := t.TempDir()
		activeFlavorFile = filepath.Join(tmp, "nonexistent")
		flavorsRoot = filepath.Join(tmp, "flavors")
		if err := os.MkdirAll(filepath.Join(flavorsRoot, "alpine"), 0o755); err != nil {
			t.Fatal(err)
		}
		if got := activeFlavor(); got != "alpine" {
			t.Errorf("activeFlavor() = %q, want alpine", got)
		}
	})
}

func TestPublishRuntimeFlavor(t *testing.T) {
	save := runtimeFlavorFile
	defer func() { runtimeFlavorFile = save }()
	runtimeFlavorFile = filepath.Join(t.TempDir(), "run", "peacock", "active-flavor")

	if err := publishRuntimeFlavor("arch"); err != nil {
		t.Fatal(err)
	}
	if got, err := os.ReadFile(runtimeFlavorFile); err != nil || string(got) != "arch\n" {
		t.Fatalf("runtime flavor = %q, err %v; want %q", got, err, "arch\n")
	}
	if err := publishRuntimeFlavor("void"); err != nil {
		t.Fatal(err)
	}
	if got, err := os.ReadFile(runtimeFlavorFile); err != nil || string(got) != "void\n" {
		t.Fatalf("runtime flavor overwrite = %q, err %v; want %q", got, err, "void\n")
	}
}

func TestInstallFlavorClient(t *testing.T) {
	save := flavorClientSrc
	defer func() { flavorClientSrc = save }()

	srcDir := t.TempDir()
	src := filepath.Join(srcDir, "peacock-install")
	const body = "#!/bin/sh\necho client\n"
	if err := os.WriteFile(src, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	flavorClientSrc = src

	root := t.TempDir()
	installFlavorClient(root)
	dst := filepath.Join(root, "usr", "local", "bin", "peacock-install")
	got, err := os.ReadFile(dst)
	if err != nil {
		t.Fatalf("read installed client: %v", err)
	}
	if string(got) != body {
		t.Errorf("client contents = %q, want %q", got, body)
	}
	st, err := os.Stat(dst)
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0o755 {
		t.Errorf("client mode = %o, want 755", st.Mode().Perm())
	}

	// A missing source is a silent no-op (older base without the client).
	flavorClientSrc = filepath.Join(srcDir, "missing")
	root2 := t.TempDir()
	installFlavorClient(root2)
	if _, err := os.Stat(filepath.Join(root2, "usr")); !os.IsNotExist(err) {
		t.Errorf("missing source created %s/usr (err=%v)", root2, err)
	}
}

func TestStartAgent(t *testing.T) {
	saveBin, saveDir := agentBin, agentSocketDir
	defer func() { agentBin, agentSocketDir = saveBin, saveDir }()

	t.Run("disabled", func(t *testing.T) {
		t.Setenv("PEACOCK_DISABLE_AGENT", "1")
		agentBin = filepath.Join(t.TempDir(), "does-not-exist")
		if got := startAgent(); got != 0 {
			t.Errorf("startAgent(disabled) = %d, want 0", got)
		}
	})

	t.Run("missing binary", func(t *testing.T) {
		t.Setenv("PEACOCK_DISABLE_AGENT", "0")
		agentBin = filepath.Join(t.TempDir(), "does-not-exist")
		if got := startAgent(); got != 0 {
			t.Errorf("startAgent(missing) = %d, want 0", got)
		}
	})

	t.Run("launches and returns pid", func(t *testing.T) {
		t.Setenv("PEACOCK_DISABLE_AGENT", "0")
		dir := t.TempDir()
		agentBin = filepath.Join(dir, "ftr-agent")
		if err := os.WriteFile(agentBin, []byte("#!/bin/sh\nsleep 30\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		agentSocketDir = filepath.Join(dir, "run", "peacock")
		pid := startAgent()
		if pid <= 0 {
			t.Fatalf("startAgent() = %d, want > 0", pid)
		}
		if st, err := os.Stat(agentSocketDir); err != nil || !st.IsDir() {
			t.Errorf("socket dir not created: %v", err)
		}
		_ = syscall.Kill(pid, syscall.SIGKILL)
		var ws syscall.WaitStatus
		if _, err := syscall.Wait4(pid, &ws, 0, nil); err != nil {
			t.Errorf("reaping fake agent: %v", err)
		}
	})
}

func TestFlavorWifiManager(t *testing.T) {
	t.Run("none", func(t *testing.T) {
		if got := flavorWifiManager(t.TempDir()); got != "" {
			t.Errorf("flavorWifiManager(empty) = %q, want \"\"", got)
		}
	})

	t.Run("systemd enabled unit", func(t *testing.T) {
		root := t.TempDir()
		wants := filepath.Join(root, "etc/systemd/system/multi-user.target.wants")
		if err := os.MkdirAll(wants, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink("/usr/lib/systemd/system/NetworkManager.service",
			filepath.Join(wants, "NetworkManager.service")); err != nil {
			t.Fatal(err)
		}
		if got := flavorWifiManager(root); got != "" {
			t.Fatalf("NetworkManager without a supplicant took ownership: %s", got)
		}
		bin := filepath.Join(root, "usr/sbin/wpa_supplicant")
		if err := os.MkdirAll(filepath.Dir(bin), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(bin, nil, 0755); err != nil {
			t.Fatal(err)
		}
		if got := flavorWifiManager(root); got != "NetworkManager.service" {
			t.Errorf("flavorWifiManager = %q, want NetworkManager.service", got)
		}
	})

	t.Run("systemd-networkd alone is not a wifi manager", func(t *testing.T) {
		root := t.TempDir()
		wants := filepath.Join(root, "etc/systemd/system/multi-user.target.wants")
		if err := os.MkdirAll(wants, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink("/usr/lib/systemd/system/systemd-networkd.service",
			filepath.Join(wants, "systemd-networkd.service")); err != nil {
			t.Fatal(err)
		}
		if got := flavorWifiManager(root); got != "" {
			t.Errorf("flavorWifiManager(networkd only) = %q, want \"\"", got)
		}
	})

	t.Run("openrc runlevel", func(t *testing.T) {
		root := t.TempDir()
		dir := filepath.Join(root, "etc/runlevels/default")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "iwd"), nil, 0o755); err != nil {
			t.Fatal(err)
		}
		if got := flavorWifiManager(root); got != "iwd" {
			t.Errorf("flavorWifiManager = %q, want iwd", got)
		}
	})
}

func TestStartNetDaemonMissing(t *testing.T) {
	save := netdBin
	defer func() { netdBin = save }()
	netdBin = filepath.Join(t.TempDir(), "missing-peacock-net")
	if startNetDaemon() {
		t.Error("startNetDaemon(missing) = true, want false")
	}
}

func TestStartNTPDaemonMissing(t *testing.T) {
	save := ntpdBin
	defer func() { ntpdBin = save }()
	ntpdBin = filepath.Join(t.TempDir(), "missing-peacock-ntp")
	if startNTPDaemon() {
		t.Error("startNTPDaemon(missing) = true, want false")
	}
}

func TestStartNTPDaemonRunsDaemon(t *testing.T) {
	save := ntpdBin
	defer func() { ntpdBin = save }()

	dir := t.TempDir()
	argsFile := filepath.Join(dir, "args")
	ntpdBin = filepath.Join(dir, "peacock-ntp")
	script := "#!/bin/sh\nprintf '%s\\n' \"$*\" > " + argsFile + "\n"
	if err := os.WriteFile(ntpdBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	if !startNTPDaemon() {
		t.Fatal("startNTPDaemon() = false, want true")
	}
	var got string
	for i := 0; i < 200; i++ {
		data, err := os.ReadFile(argsFile)
		if err == nil {
			got = strings.TrimSpace(string(data))
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if got != "daemon" {
		t.Errorf("peacock-ntp invoked with %q, want %q", got, "daemon")
	}
}

func TestStopNTPDaemonMissing(t *testing.T) {
	save := ntpdBin
	defer func() { ntpdBin = save }()
	ntpdBin = filepath.Join(t.TempDir(), "missing-peacock-ntp")
	stopNTPDaemon() // must be a silent no-op when the package is absent
}

func TestSuperviseRestartsAgent(t *testing.T) {
	saveReady, saveBin, saveDir, saveDelay := readyFile, agentBin, agentSocketDir, agentRestartDelay
	defer func() {
		readyFile, agentBin, agentSocketDir, agentRestartDelay = saveReady, saveBin, saveDir, saveDelay
	}()
	t.Setenv("PEACOCK_DISABLE_AGENT", "0")

	dir := t.TempDir()
	readyFile = filepath.Join(dir, "ready")
	agentSocketDir = filepath.Join(dir, "run", "peacock")
	starts := filepath.Join(dir, "starts")
	agentBin = filepath.Join(dir, "ftr-agent")
	script := "#!/bin/sh\necho x >> " + starts + "\nexit 0\n"
	if err := os.WriteFile(agentBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	agentRestartDelay = 10 * time.Millisecond

	// A flavor that signals ready, then stays alive long enough to see
	// several agent restarts before it exits cleanly.
	flavor := exec.Command("sh", "-c", "touch \"$1\"; sleep 1.5", "sh", readyFile)
	if err := flavor.Start(); err != nil {
		t.Fatal(err)
	}
	agentPID := startAgent()
	if agentPID <= 0 {
		t.Fatalf("startAgent() = %d, want > 0", agentPID)
	}

	res, killPID := supervise(flavor.Process.Pid, agentPID)
	if res != outcomePoweroff {
		t.Errorf("supervise() = %s, want %s", res, outcomePoweroff)
	}
	if killPID != 0 {
		t.Errorf("supervise() killPID = %d, want 0", killPID)
	}
	_ = flavor.Process.Release()

	data, err := os.ReadFile(starts)
	if err != nil {
		t.Fatalf("read agent start count: %v", err)
	}
	if n := strings.Count(string(data), "x"); n < 3 {
		t.Errorf("agent started %d times, want at least 3 (initial + restarts)", n)
	}

	// supervise returns as soon as the flavor is reaped; a freshly
	// restarted agent may still be a zombie.
	for i := 0; i < 20; i++ {
		var ws syscall.WaitStatus
		pid, err := syscall.Wait4(-1, &ws, syscall.WNOHANG, nil)
		if err == syscall.ECHILD || pid == 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func writeTestFile(t *testing.T, path, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestMigrateLegacyPeacockTree(t *testing.T) {
	base := t.TempDir()
	legacy := filepath.Join(base, "peacock")
	cfg := filepath.Join(base, "etc", "peacock")
	state := filepath.Join(base, "var", "lib", "peacock")
	logs := filepath.Join(base, "var", "log", "peacock")

	old := map[string]string{
		filepath.Join(legacy, "etc", "active-flavor"):           "arch\n",
		filepath.Join(legacy, "etc", "blueprints-base"):         "https://example.invalid/blueprints\n",
		filepath.Join(legacy, "etc", "network", "wpa.conf"):     "ssid=test\n",
		filepath.Join(legacy, "etc", "network", "wifi-country"): "US\n",
		filepath.Join(legacy, "etc", "oobe", ".done"):           "done\n",
		filepath.Join(legacy, "etc", "oobe", "answers.toml"):    "[answers]\n",
		filepath.Join(legacy, "etc", "oobe", "touch-debug.log"): "ev0\n",
		filepath.Join(legacy, ".flavor-ready"):                  "stale\n",
	}
	for p, body := range old {
		writeTestFile(t, p, body)
	}

	migrateLegacyPeacockTree(legacy, cfg, state, logs)

	for p := range old {
		if _, err := os.Stat(p); !os.IsNotExist(err) {
			t.Errorf("legacy path %s still exists (err=%v)", p, err)
		}
	}
	want := map[string]string{
		filepath.Join(cfg, "active-flavor"):           "arch\n",
		filepath.Join(cfg, "blueprints-base"):         "https://example.invalid/blueprints\n",
		filepath.Join(cfg, "network", "wpa.conf"):     "ssid=test\n",
		filepath.Join(cfg, "network", "wifi-country"): "US\n",
		filepath.Join(state, "oobe", ".done"):         "done\n",
		filepath.Join(state, "oobe", "answers.toml"):  "[answers]\n",
		filepath.Join(logs, "oobe-touch-debug.log"):   "ev0\n",
	}
	for p, body := range want {
		got, err := os.ReadFile(p)
		if err != nil {
			t.Errorf("read migrated %s: %v", p, err)
			continue
		}
		if string(got) != body {
			t.Errorf("migrated %s = %q, want %q", p, got, body)
		}
	}
	if _, err := os.Stat(legacy); !os.IsNotExist(err) {
		t.Errorf("legacy root still exists after a clean migration (err=%v)", err)
	}
}

func TestMigrateLegacyPeacockTreeKeepsUnknown(t *testing.T) {
	base := t.TempDir()
	legacy := filepath.Join(base, "peacock")
	cfg := filepath.Join(base, "etc", "peacock")
	state := filepath.Join(base, "var", "lib", "peacock")
	logs := filepath.Join(base, "var", "log", "peacock")

	writeTestFile(t, filepath.Join(legacy, "etc", "active-flavor"), "void\n")
	writeTestFile(t, filepath.Join(legacy, "bin", "custom-tool"), "keep me\n")

	migrateLegacyPeacockTree(legacy, cfg, state, logs)

	if got, err := os.ReadFile(filepath.Join(cfg, "active-flavor")); err != nil || string(got) != "void\n" {
		t.Errorf("active-flavor migration: got %q, err %v", got, err)
	}
	if _, err := os.Stat(filepath.Join(legacy, "bin", "custom-tool")); err != nil {
		t.Errorf("unknown legacy file was removed: %v", err)
	}
	if _, err := os.Stat(legacy); err != nil {
		t.Errorf("legacy root should survive unknown content: %v", err)
	}
}

func TestMigrateLegacyPeacockTreeNewPathWins(t *testing.T) {
	base := t.TempDir()
	legacy := filepath.Join(base, "peacock")
	cfg := filepath.Join(base, "etc", "peacock")
	state := filepath.Join(base, "var", "lib", "peacock")
	logs := filepath.Join(base, "var", "log", "peacock")

	writeTestFile(t, filepath.Join(legacy, "etc", "active-flavor"), "old\n")
	writeTestFile(t, filepath.Join(cfg, "active-flavor"), "new\n")

	migrateLegacyPeacockTree(legacy, cfg, state, logs)

	if got, err := os.ReadFile(filepath.Join(cfg, "active-flavor")); err != nil || string(got) != "new\n" {
		t.Errorf("new active-flavor was overwritten: got %q, err %v", got, err)
	}
}

func TestMigrateLegacyOOBEState(t *testing.T) {
	saveRoot := oobeStateRoot
	defer func() { oobeStateRoot = saveRoot }()

	t.Run("marker and answers move to the active flavor", func(t *testing.T) {
		oobeStateRoot = filepath.Join(t.TempDir(), "oobe")
		writeTestFile(t, filepath.Join(oobeStateRoot, ".done"), "done\n")
		writeTestFile(t, filepath.Join(oobeStateRoot, "answers.toml"), "[answers]\nuser = \"old\"\n")

		migrateLegacyOOBEState("arch")

		if got, err := os.ReadFile(oobeMarkerPath("arch")); err != nil || string(got) != "done\n" {
			t.Errorf("per-flavor marker = %q, err %v", got, err)
		}
		if got, err := os.ReadFile(oobeAnswersPath("arch")); err != nil || !strings.Contains(string(got), `user = "old"`) {
			t.Errorf("per-flavor answers = %q, err %v", got, err)
		}
		if _, err := os.Stat(filepath.Join(oobeStateRoot, ".done")); !os.IsNotExist(err) {
			t.Errorf("legacy marker still exists (err=%v)", err)
		}
		if _, err := os.Stat(filepath.Join(oobeStateRoot, "answers.toml")); !os.IsNotExist(err) {
			t.Errorf("legacy answers still exist (err=%v)", err)
		}
	})

	t.Run("idempotent and never overwrites per-flavor state", func(t *testing.T) {
		oobeStateRoot = filepath.Join(t.TempDir(), "oobe")
		writeTestFile(t, oobeMarkerPath("arch"), "done\n")
		writeTestFile(t, oobeAnswersPath("arch"), "[answers]\nuser = \"new\"\n")
		writeTestFile(t, filepath.Join(oobeStateRoot, ".done"), "done\n")
		writeTestFile(t, filepath.Join(oobeStateRoot, "answers.toml"), "[answers]\nuser = \"legacy\"\n")

		migrateLegacyOOBEState("arch")

		if got, err := os.ReadFile(oobeAnswersPath("arch")); err != nil || !strings.Contains(string(got), `user = "new"`) {
			t.Errorf("per-flavor answers were overwritten: %q, err %v", got, err)
		}
		if _, err := os.Stat(filepath.Join(oobeStateRoot, ".done")); !os.IsNotExist(err) {
			t.Errorf("legacy marker survived migration (err=%v)", err)
		}
	})

	t.Run("no legacy state is a no-op", func(t *testing.T) {
		oobeStateRoot = filepath.Join(t.TempDir(), "oobe")
		migrateLegacyOOBEState("arch")
		if _, err := os.Stat(oobeStateDir("arch")); !os.IsNotExist(err) {
			t.Errorf("migration created state for a clean install (err=%v)", err)
		}
	})
}

func TestMaybeRunOOBE(t *testing.T) {
	saveBin, saveRoot := oobeBin, oobeStateRoot
	defer func() { oobeBin, oobeStateRoot = saveBin, saveRoot }()

	tmp := t.TempDir()
	oobeStateRoot = filepath.Join(tmp, "oobe")
	root := filepath.Join(tmp, "flavors", "arch")
	if err := os.MkdirAll(root, 0o755); err != nil {
		t.Fatal(err)
	}
	argsPath := filepath.Join(tmp, "args")
	oobeBin = filepath.Join(tmp, "fake-oobe")
	script := "#!/bin/sh\nprintf '%s\\n' \"$@\" > " + argsPath + "\nexit 0\n"
	if err := os.WriteFile(oobeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	maybeRunOOBE("arch", root)

	if _, err := os.Stat(oobeMarkerPath("arch")); err != nil {
		t.Fatalf("OOBE marker not written: %v", err)
	}
	args, err := os.ReadFile(argsPath)
	if err != nil {
		t.Fatalf("fake OOBE did not run: %v", err)
	}
	if !strings.Contains(string(args), "--answers\n"+oobeAnswersPath("arch")+"\n") {
		t.Errorf("OOBE args = %q, want --answers %s", args, oobeAnswersPath("arch"))
	}
	if !strings.Contains(string(args), "--root\n"+root+"\n") {
		t.Errorf("OOBE args = %q, want --root %s", args, root)
	}

	// A configured flavor must not run the OOBE again.
	if err := os.Remove(argsPath); err != nil {
		t.Fatal(err)
	}
	maybeRunOOBE("arch", root)
	if _, err := os.Stat(argsPath); !os.IsNotExist(err) {
		t.Errorf("OOBE ran again for an already-configured flavor (err=%v)", err)
	}

	// A legacy global marker is authoritative for the active flavor and is
	// consumed without re-running the OOBE.
	writeTestFile(t, filepath.Join(oobeStateRoot, ".done"), "done\n")
	broken := filepath.Join(tmp, "flavors", "broken")
	if err := os.MkdirAll(broken, 0o755); err != nil {
		t.Fatal(err)
	}
	maybeRunOOBE("broken", broken)
	if _, err := os.Stat(oobeMarkerPath("broken")); err != nil {
		t.Errorf("legacy marker was not migrated: %v", err)
	}
	if _, err := os.Stat(argsPath); !os.IsNotExist(err) {
		t.Errorf("OOBE ran despite a legacy marker (err=%v)", err)
	}

	// A failed OOBE leaves no marker, so the next boot retries.
	failRoot := filepath.Join(tmp, "flavors", "fail")
	if err := os.MkdirAll(failRoot, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(oobeBin, []byte("#!/bin/sh\nexit 1\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	maybeRunOOBE("fail", failRoot)
	if _, err := os.Stat(oobeMarkerPath("fail")); !os.IsNotExist(err) {
		t.Errorf("failed OOBE wrote a marker (err=%v)", err)
	}
}

func TestSystemdUnitFromCmdline(t *testing.T) {
	cases := []struct {
		name    string
		cmdline string
		want    string
	}{
		{"present", "quiet systemd.unit=multi-user.target console=tty0", "multi-user.target"},
		{"instance", "systemd.unit=getty@tty1.service", "getty@tty1.service"},
		{"absent", "quiet console=tty0 rootwait ro", ""},
		{"empty", "systemd.unit= console=tty0", ""},
		{"initrd variant ignored", "rd.systemd.unit=rescue.target", ""},
		{"shell metacharacters rejected", "systemd.unit=multi-user.target;reboot", ""},
		{"space would split", "systemd.unit=multi-user.target extra", "multi-user.target"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := systemdUnitFromCmdline(tc.cmdline); got != tc.want {
				t.Errorf("systemdUnitFromCmdline(%q) = %q, want %q", tc.cmdline, got, tc.want)
			}
		})
	}
}

func TestProjectDeviceOverlay(t *testing.T) {
	saveSrc, saveRun := deviceOverlaySrc, deviceOverlayRun
	defer func() { deviceOverlaySrc, deviceOverlayRun = saveSrc, saveRun }()

	src := t.TempDir()
	run := src // stageDeviceOverlay bind-mounts src at run; tests model that with one dir.
	deviceOverlaySrc, deviceOverlayRun = src, run

	rule := filepath.Join("etc", "udev", "rules.d", "99-peacock-daisy-touch.rules")
	xorg := filepath.Join("etc", "X11", "xorg.conf.d", "40-peacock-daisy-touch.conf")
	writeTestFile(t, filepath.Join(src, rule), "rule\n")
	writeTestFile(t, filepath.Join(src, xorg), "xorg\n")

	root := t.TempDir()
	projectDeviceOverlay(root)

	for _, rel := range []string{rule, xorg} {
		target, err := os.Readlink(filepath.Join(root, rel))
		if err != nil {
			t.Fatalf("readlink %s: %v", rel, err)
		}
		if want := filepath.Join(run, rel); target != want {
			t.Errorf("link %s -> %q, want %q", rel, target, want)
		}
	}
	manifest := filepath.Join(root, "var", "lib", "peacock", "device-overlay.list")
	data, err := os.ReadFile(manifest)
	if err != nil {
		t.Fatalf("read manifest: %v", err)
	}
	if !strings.Contains(string(data), rule) || !strings.Contains(string(data), xorg) {
		t.Errorf("manifest = %q, want both overlay paths", data)
	}

	// Remove one overlay file and add another: the stale link must disappear
	// and the new one must appear on the next projection.
	if err := os.Remove(filepath.Join(src, xorg)); err != nil {
		t.Fatal(err)
	}
	newRel := filepath.Join("etc", "udev", "rules.d", "98-peacock-new.rules")
	writeTestFile(t, filepath.Join(src, newRel), "new\n")
	projectDeviceOverlay(root)

	if _, err := os.Lstat(filepath.Join(root, xorg)); !os.IsNotExist(err) {
		t.Errorf("stale overlay link survived (err=%v)", err)
	}
	if _, err := os.Readlink(filepath.Join(root, newRel)); err != nil {
		t.Errorf("new overlay link missing: %v", err)
	}
}

func TestProjectDeviceOverlayKeepsFlavorFile(t *testing.T) {
	saveSrc, saveRun := deviceOverlaySrc, deviceOverlayRun
	defer func() { deviceOverlaySrc, deviceOverlayRun = saveSrc, saveRun }()

	src := t.TempDir()
	run := src // stageDeviceOverlay bind-mounts src at run; tests model that with one dir.
	deviceOverlaySrc, deviceOverlayRun = src, run
	rel := filepath.Join("etc", "udev", "rules.d", "99-peacock-daisy-touch.rules")
	writeTestFile(t, filepath.Join(src, rel), "base\n")

	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, rel), "flavor\n")
	projectDeviceOverlay(root)

	got, err := os.ReadFile(filepath.Join(root, rel))
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != "flavor\n" {
		t.Errorf("flavor-owned file = %q, want %q", got, "flavor\n")
	}
	data, _ := os.ReadFile(filepath.Join(root, "var", "lib", "peacock", "device-overlay.list"))
	if strings.Contains(string(data), rel) {
		t.Errorf("manifest claims a flavor-owned file: %q", data)
	}
}

func TestProjectDeviceOverlayFollowsInternalSymlink(t *testing.T) {
	saveSrc, saveRun := deviceOverlaySrc, deviceOverlayRun
	defer func() { deviceOverlaySrc, deviceOverlayRun = saveSrc, saveRun }()

	src := t.TempDir()
	run := src
	deviceOverlaySrc, deviceOverlayRun = src, run
	rel := filepath.Join("etc", "udev", "rules.d", "99-peacock-test.rules")
	writeTestFile(t, filepath.Join(src, rel), "rule\n")

	root := t.TempDir()
	// A usr-merged /etc/udev that stays inside the flavor is legitimate and
	// must be followed; only links that leave the root are refused.
	if err := os.MkdirAll(filepath.Join(root, "usr", "lib", "udev"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(root, "etc"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(root, "usr", "lib", "udev"), filepath.Join(root, "etc", "udev")); err != nil {
		t.Fatal(err)
	}
	projectDeviceOverlay(root)

	target, err := os.Readlink(filepath.Join(root, "usr", "lib", "udev", "rules.d", "99-peacock-test.rules"))
	if err != nil {
		t.Fatalf("readlink through internal symlink: %v", err)
	}
	if want := filepath.Join(run, rel); target != want {
		t.Errorf("link -> %q, want %q", target, want)
	}
}

func TestProjectDeviceOverlayRejectsTraversal(t *testing.T) {
	saveSrc, saveRun := deviceOverlaySrc, deviceOverlayRun
	defer func() { deviceOverlaySrc, deviceOverlayRun = saveSrc, saveRun }()

	src := t.TempDir()
	run := src // stageDeviceOverlay bind-mounts src at run; tests model that with one dir.
	deviceOverlaySrc, deviceOverlayRun = src, run
	root := t.TempDir()

	// A manifest line that escapes the root must not remove anything outside.
	outside := filepath.Join(filepath.Dir(root), "outside")
	writeTestFile(t, outside, "keep\n")
	manifest := filepath.Join(root, "var", "lib", "peacock", "device-overlay.list")
	writeTestFile(t, manifest, "../outside\n/abs/outside\n")
	projectDeviceOverlay(root)
	if _, err := os.Stat(outside); err != nil {
		t.Errorf("traversal manifest removed a file outside the root: %v", err)
	}

	// A symlinked parent that leaves the root must not be followed, and must
	// not have directories created through it.
	outsideDir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "etc"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outsideDir, filepath.Join(root, "etc", "udev")); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(src, "etc", "udev", "evil.rules"), "evil\n")
	projectDeviceOverlay(root)
	if _, err := os.Lstat(filepath.Join(outsideDir, "evil.rules")); !os.IsNotExist(err) {
		t.Errorf("overlay followed a symlink outside the flavor (err=%v)", err)
	}
	if _, err := os.Stat(filepath.Join(outsideDir, "rules.d")); !os.IsNotExist(err) {
		t.Errorf("overlay created directories outside the flavor (err=%v)", err)
	}
}

func TestDevModeRequiresCompletedSetupAndExplicitConsent(t *testing.T) {
	state := t.TempDir()
	write := func(name, content string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(state, name), []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write("dev-mode", "enabled\n")
	if devModeEnabled(state) {
		t.Fatal("unfinished setup enabled SSH")
	}
	write(".done", "done\n")
	if !devModeEnabled(state) {
		t.Fatal("completed setup ignored Dev mode")
	}
	write("dev-mode", "false\n")
	if devModeEnabled(state) {
		t.Fatal("invalid marker enabled SSH")
	}
	if err := os.Remove(filepath.Join(state, "dev-mode")); err != nil {
		t.Fatal(err)
	}
	if devModeEnabled(state) {
		t.Fatal("missing marker enabled SSH")
	}
}
