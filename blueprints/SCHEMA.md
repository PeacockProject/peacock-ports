# Blueprint schema

A **blueprint** is a declarative TOML of stages — each a UI spec + a shell **action** — served from
genmirror under `blueprints/<channel>/` and executed by the shared **blueprint runner**
(`bp_run_stage_action`). Nothing about installing or configuring PeacockOS is baked into the
recovery image or the builder; it's all served, so a change is a one-file re-upload — no PRP/image
rebuild.

## Layout (per-flavor folders)

```
blueprints/<channel>/
  index.toml                      # served flavor list — [[flavor]] id/name
  catalog/desktops.toml           # shared desktop/login package matrix (signed)
  catalog/previews/*.png          # optional selection previews (not rendered yet)
  <flavor>/install.toml           # kind=install   — base-install instructions
  <flavor>/configure.toml         # kind=oobe      — first-boot setup
  <flavor>/*.sh                   # action_script files (path relative to <flavor>/)
```

`catalog/` is **not** a flavor: it has no `configure.toml` and is excluded from
flavor discovery by `tools/publish-blueprints.sh`. It is signed and uploaded
alongside the flavor directories, and every `configure.toml` points at it with
`[catalog] file = "catalog/desktops.toml"`.

Each flavor folder owns BOTH its install and its configure blueprints:

| file | `kind` | run by | `ROOT` | purpose |
|------|--------|--------|--------|---------|
| `<flavor>/install.toml` | `install` | **PRP** | the target mount | how to bring up THIS flavor's **base**: where to fetch its rootfs tarball, extract it into `/flavors/<flavor>`, post-extract prep, native repo + signing key, `active-flavor`. PRP owns only the *mechanism* (partition/mkfs/mount the target, Peacock base layer, bootloader). |
| `<flavor>/configure.toml` | `oobe` | **base OOBE** (first boot) + the **builder** (build time) | `/flavors/<active>` (boot) or the rootfs being built | first-boot setup: account, hostname, desktop, DM, timezone, native repo + signing key — the polymorphic UI the user fills in. |
| `index.toml` | — | PRP | — | lists available flavors (`[[flavor]]` id/name) so the installer's flavor list is served, not hardcoded. |

The same `configure.toml` actions run in two places via the `run_in_target` shim
(`chroot "$ROOT" "$@"`) — the builder at build time and the base OOBE on first boot — so it's the
**single source of truth** for flavor config (no duplicate `rootfs.go` heredocs).

The runner renders a screen per stage from the declared fields (a *polymorphic UI* — the UI is
whatever the TOML says), collects answers, and runs each stage's action.

## Application selection

Every configure blueprint ends with a visible `packages` stage. Its toggles
select additional packages. Turning a toggle off leaves the base and desktop
dependencies in place. The terminal, file manager and browser start enabled
for graphical sessions. Console installs offer command-line tools only.

Graphical installs offer a default-on pair of flavor wallpapers. The native
package includes Plasma entries and GNOME Mobile and Phosh backgrounds.
Kali also enables mobile utilities by default.
Plasma Mobile uses QMLKonsole, Dolphin and Angelfish. Local security auditing
(Lynis) and packet analysis (TShark and tcpdump) are independent opt-ins.
Installing them grants no extra packet capture privileges.

Each flavor's signed `packages.sh` maps literal `true` values to fixed package
names. Missing answers request no extras, preserving existing noninteractive
builds. A failed package transaction can be retried without reinstalling the
desktop. Run `python3 tests/test_package_selection.py` to exercise the package
manager arguments without installing software.

## Dev mode

The `devmode` stage in each configure blueprint defaults to `dev_mode=false`.
With Dev mode on, **anyone connected over USB has passwordless root access**
after first-boot setup completes. Only enable it on development devices.

- Run `ssh -p 2222 root@172.16.42.1` for the Peacock base.
- Run `ssh root@172.16.42.1` for the active flavor.
- Copy files with `scp -P 2222 file root@172.16.42.1:/tmp/` for the base or omit `-P 2222` for the flavor.

Both sessions use the base Dropbear and enter the selected root and namespaces.
The guest needs no SSH packages. The setting belongs to the selected flavor.
To disable it from the base, remove `/var/lib/peacock/oobe/<flavor>/dev-mode`
and reboot. Normal RNDIS, DHCP and WebUSB setup remain available.

Deploy peacock-init 0.3.4, peacock-netdbg 0.1.5, sftp-server 10.6p2 and Dropbear 2022.83-2
or later together before enabling the toggle.

## File layout (per flavor)

```toml
schema = 1                       # blueprint schema version (this doc = 1)
flavor = "arch"                  # must match the flavor-<name> metapackage
title  = "Arch (PeacockOS)"

[[stage]] ...                    # ordered stages (see below)
```

## Declarative — TOML declares, scripts execute

A blueprint TOML is **purely declarative**: it says *what to ask* (fields), *the steps* (with
description text + a `script` to run), and *digests* of any downloaded archive. The actual shell
logic lives in **scripts shipped alongside the TOML** in `blueprints/<channel>/<flavor>/`, each
**minisign-signed and verified** before it runs — same trust model as the TOMLs.

## `[archive]` (install blueprints)

```toml
[archive]                        # a downloadable flavor tarball + its digest
url    = "https://…/arch-base.tar.gz"
sha256 = "…"                     # the TOML is signed ⇒ this digest is trusted; the runner exposes
                                 # it as $BP_ARCHIVE_URL / $BP_ARCHIVE_SHA256, and fetch-base.sh
                                 # verifies the download against it before extraction.
```

## `[native]` (native package repo)

A top-level table in **both** `configure.toml` and `install.toml` that points
the flavor at its native L2 package repo — packages produced by
`peacock build-native` from the same `package.toml` + `build.sh` as the port.
The runner exports the table to stage scripts as `$BP_NATIVE_*`; the shared
`native.sh` stage uses it to add the repo + signing key in either phase:

- **OOBE** (`configure.toml`): the `native` stage is hidden (no wizard page)
  and runs after `account`, before `desktop`. Desktop packages that come from
  the native repo (Void's Phosh/Plasma Mobile) and the mobile helper packages
  are therefore installable by the later stages. It runs for every desktop
  (including `none`), so an installed flavor always has the repo.
- **PRP install** (`install.toml`): the `native` stage runs after `prep-base`,
  so a freshly installed flavor has the repo + key before its first boot.

`native.sh` finds the flavor root from `$ROOT` in OOBE, or from
`$ANS_target/flavors/$ANS_flavor` in the install phase (where `$ROOT` is the
Peacock base). It verifies the downloaded key against `key_sha256` before
trusting it, then writes the distro-specific repo config and key. Arch also
imports the key into the pacman keyring; RPM flavors import it into the rpm
database; Void installs it under its xbps fingerprint name. `native.sh` is the
**only** script that sets up the repo: `desktop.sh` and `mobile.sh` assume it
has already run and never repeat the key/repo work.

```toml
[native]
repo_base  = "https://genmirror.peacockos.org/native/arch"  # channel parent
channel    = "edge"                                         # default: edge
key_name   = "peacock-native.gpg"                           # published key file
key_sha256 = "…"      # SHA-256 of the key file; "" = HTTPS-only trust
```

Keep the table identical in `install.toml` and `configure.toml`: PRP uses the
install copy, the OOBE/builder uses the configure copy, and both must trust the
same repo + key.

`repo_base`/`channel` resolve to `<repo_base>/<channel>`, and the stage derives
the package-manager architecture (e.g. `aarch64`, `arm64`) before using
`<repo_base>/<channel>/<arch>/`. Per-flavor key filenames:

| flavor | key_name |
|--------|----------|
| arch | `peacock-native.gpg` |
| alpine | `peacock-native.rsa.pub` |
| debian, kali | `peacock-native.asc` |
| opensuse, fedora | `RPM-GPG-KEY-peacock-native` |
| void | `peacock-native.plist` (installed under its xbps fingerprint name) |

An empty `key_sha256` means the repo is trusted over HTTPS only until the
production key is published. Void is the exception: xbps rejects unsigned
remote repositories, so its `[native]` table must pin a key before the native
stage can run. Local testing can override the URL/key with
`PEACOCK_NATIVE_REPO`, `PEACOCK_NATIVE_ARCH_REPO`, `PEACOCK_NATIVE_KEY`, and
`PEACOCK_NATIVE_KEY_URL`.


## `[catalog]` (shared desktop/login matrix)

A top-level table in every `configure.toml` that binds its desktop and login
dropdowns to one shared file instead of repeating package lists per flavor:

```toml
[catalog]
file = "catalog/desktops.toml"   # relative to the channel root
```

The runner derives the location from the blueprint source: for a remote
blueprint it strips the flavor segment from the base URL and fetches
`<channel-root>/catalog/desktops.toml`; for `--local` it reads
`<blueprint-dir>/../catalog/desktops.toml`. The file is fetched and
minisign-verified with the same key as the blueprint before any UI is shown.
The catalog has its own `schema = 1` (independent of the blueprint schema).

```toml
schema = 1
id     = "desktops"

[[desktop]]
id      = "xfce"          # stable lowercase id -> $BP_DESKTOP_ID
label   = "XFCE"          # user-visible option AND stored answer value
session = "xfce"          # helper session id -> $BP_DESKTOP_SESSION
mobile  = false           # true: the mobile helper/autologin stage applies
requires = ["accel"]      # optional [capabilities] names -> option gate
preview = "previews/xfce.png"  # absolute URL or relative to catalog/
  [desktop.packages]      # distro repo packages, by flavor
  arch = ["xfce4", "xfce4-goodies", "xorg-server"]
  [desktop.native]        # Peacock native repo packages, by flavor
  [desktop.fallback]      # optional second attempt (Fedora group fallback)

[[login]]
id      = "sddm"
label   = "SDDM"
preview = "previews/sddm.png"
  [login.packages]
  arch = ["sddm"]
  [login.service]         # systemd/openrc service id, by flavor
  default = "sddm"
  [login.binary]          # Debian/Kali /etc/X11/default-display-manager path
  default = "/usr/bin/sddm"
```

Resolution rules:

- `packages[flavor]` installs from the distro's own repo; `native[flavor]`
  installs from the Peacock native repo; both are installed (distro first)
  when both are present.
- `fallback[flavor]` is an optional second package set tried when the primary
  install fails (currently Fedora's environment → group fallback).
- An option is offered only when it has at least one of `packages[flavor]` or
  `native[flavor]`. If neither exists, the option is hidden for that flavor
  and `tools/verify-blueprints.py` prints a warning so the mapping gets
  implemented.
- `requires` entries are ANDed and must all be available; an unavailable
  requirement hides the option and `--apply` rejects a stale answer.
- `label` is the stored answer, so existing answers such as `XFCE`,
  `KDE Plasma`, and `SDDM` keep working. `id` is what scripts see. A stored
  answer may also be the entry's `id` (or a desktop's helper `session`); the
  builder and `--set` use that spelling, and binding canonicalizes it to the
  label before capability checks and `BP_*` export.
- `preview` is carried in the parsed catalog for future selection thumbnails.
  It may be an absolute URL or a path relative to the catalog directory; the
  current UI does not render it yet.

### Binding a field

A dropdown field opts in with `catalog = "desktop"` or `catalog = "login"`:

```toml
  [[stage.field]]
  key     = "desktop"
  type    = "dropdown"
  label   = "DESKTOP"
  catalog = "desktop"
  default = "none"
```

`bp_bind_catalog()` prepends `none`, appends every available catalog label
filtered by flavor and capabilities, records each entry's `requires` as
`option_reqs`, and resets an unavailable default to `none`. Bound fields do
not declare `options` or `option_requires` themselves.

## `[capabilities]` (option gating)

A top-level table that declares named hardware probes used to gate dropdown
options. Each value is a POSIX shell command; the capability is **available**
when the command exits 0. `bp_load()` evaluates every probe (with a 5-second
timeout and output discarded) before the UI renders, so an option whose
capability is unavailable never appears. A capability that is not declared, or
whose probe fails, is treated as unavailable (fail closed).

```toml
[capabilities]
accel = "ls /dev/dri/renderD* >/dev/null 2>&1"
```

Attach a capability to individual dropdown options with `option_requires`:

```toml
  [[stage.field]]
  key     = "desktop"
  type    = "dropdown"
  options = ["none","XFCE","Phosh","Sway"]
  default = "none"
  option_requires = { Phosh = "accel" }
```

The option is removed from the dropdown when `accel` is unavailable; if it was
the default, the first remaining option becomes the default. Catalog entries
declare the same gate with `requires = ["accel"]` instead of
`option_requires`. The headless `--apply` path re-checks captured answers and
refuses to run a stage whose answer selects a gated option, and the runner
exports each capability to the stage scripts as both `$cap_<name>` and
`$BP_CAP_<NAME>` (`1`/`0`). Scripts must treat `0` as a hard failure for
packages that need the capability, so a directly invoked script cannot bypass
the UI gate. The desktop scripts also re-check the selected entry's
`$BP_DESKTOP_REQUIRES`, which works for catalog gates the same way.

## Stage

```toml
[[stage]]
id          = "desktop"          # unique within the blueprint; key in stage_status + requires
title       = "Choose a desktop" # screen title
description = "A desktop + login manager."   # description text shown under the title
requires    = ["account"]        # stage ids that must be `done` first (ordering DAG); default []
when        = "desktop != none"  # optional show-if over the answers store; "" = always shown
hidden      = true               # apply-only: no wizard page and no STEP line; default false
script      = "desktop.sh"        # sig-verified script in this flavor folder, run after capture
# action    = """ … """          # (alt) inline POSIX sh for trivial steps
# phase     = "install"|"oobe"    # defaults to the blueprint `kind`; rarely set explicitly

[[stage.field]] ...              # zero or more UI fields (a step with none is a pure action step)
```

- A stage names a **`script`** (preferred) or an inline `action`; the script is fetched + verified
  + run with `run_in_target`, `$ANS_<key>`, and `bp_log/bp_progress/bp_fail` available.
- `requires` is a DAG; the runner topologically sorts the stages.
- `hidden = true` keeps a stage in the apply order but out of the wizard: it
  gets no page, its fields (if any) are never captured, and `--apply` omits its
  `STEP`/description output. This is how repo setup and mobile autologin stay
  automatic without merging them into a visible desktop page.
- `phase` defaults to the blueprint's `kind` (`install`/`oobe`), so per-stage `phase` is rarely needed.

## Field

```toml
[[stage.field]]
key         = "user"             # answer key (stored in answers.toml [answers]); unique per blueprint
type        = "text"             # dropdown | text | password | toggle | info
label       = "USERNAME"         # shown above the control
options     = ["none","XFCE"]    # dropdown only
default     = "${host}-user"     # initial value; supports ${other_key} templating from the answers store
placeholder = "e.g. emre"        # text/password hint
validate    = "^[a-z_][a-z0-9_-]*$"   # optional regex checked on Next
required    = true               # blocks Next when empty; default false
when        = "desktop != none"  # optional per-field show-if; hidden fields are not captured
catalog     = "desktop"          # dropdown options come from [catalog] (desktop|login)
option_requires = { Phosh = "accel" }  # non-catalog dropdown: option -> [capabilities] name
```

`option_requires` is a TOML inline table keyed by the exact option string.
Options without an entry are always offered. See `[capabilities]` above.
Catalog-bound fields use `catalog` instead and must not set `options` or
`option_requires`; their gates come from the catalog entry's `requires`.

Field types:

| type       | control                       | captured value |
|------------|-------------------------------|----------------|
| `dropdown` | selector (`mk_dropdown`)      | the chosen option string |
| `text`     | one-line field (`mk_textfield`) | the entered text |
| `password` | masked field                  | the entered text — **never written to the answers store** |
| `toggle`   | switch                        | `"true"` / `"false"` |
| `info`     | static label (`mk_label`)     | nothing (display only) |

## `when` expressions

A tiny grammar evaluated against the live answers store: `key OP value`, where `OP` ∈ `==` / `!=`,
`value` is a bareword or `"quoted string"`, and terms join with `&&` / `||` (no parentheses).
Examples: `desktop != none`, `dm == SDDM && desktop != none`. Unknown keys compare as empty.

## Actions

Each stage may carry an inline `action` (POSIX sh) or an `action_script` path (fetched + verified
separately from genmirror). Either runs **after** the stage's fields are captured, with:

- answers injected as env: `$ANS_<key>` (e.g. `$ANS_user`, `$ANS_desktop`). The password is passed
  in the environment **only** for the stage that consumes it, never persisted.
- a catalog-bound selection is resolved and exported before the script runs:
  - `$BP_DESKTOP_ID`, `$BP_DESKTOP_LABEL`, `$BP_DESKTOP_SESSION`, `$BP_DESKTOP_MOBILE`
    (`1`/`0`), `$BP_DESKTOP_PACKAGES`, `$BP_DESKTOP_NATIVE_PACKAGES`,
    `$BP_DESKTOP_FALLBACK`, `$BP_DESKTOP_SOURCE` (`none`/`distro`/`native`/`both`),
    `$BP_DESKTOP_PREVIEW`, `$BP_DESKTOP_REQUIRES`
  - `$BP_DM_ID`, `$BP_DM_LABEL`, `$BP_DM_PACKAGES`, `$BP_DM_NATIVE_PACKAGES`,
    `$BP_DM_SERVICE`, `$BP_DM_BINARY`, `$BP_DM_SOURCE`, `$BP_DM_PREVIEW`
  - `none` is exported as empty strings, so scripts test `[ -z "$BP_DESKTOP_ID" ]`.
  - package variables are space-separated and are intentionally word-split by
    the package manager invocation (`# shellcheck disable=SC2086`).
- `run_in_target <cmd...>` available — `chroot "$ROOT" <cmd...>`; `$ROOT` is the flavor rootfs
  (build) or `/flavors/<active>` (OOBE). Use it for anything that must run *inside* the flavor
  (package installs, `useradd`, `localectl`, enabling services).
- stdout speaks the runner line-protocol: `STEP <i> <n> <title>` / `PROGRESS <0-100>` /
  `LOG <text>` / `DONE` / `ERROR <text>`. A helper `bp_log`/`bp_progress`/`bp_fail` is sourced.

Example:

```toml
action = """
bp_log "creating $ANS_user"
run_in_target useradd -m -G wheel "$ANS_user" || bp_fail "useradd failed"
printf '%s:%s' "$ANS_user" "$ANS_pass" | run_in_target chpasswd
"""
```

## Answers store

Persisted at **`/var/lib/peacock/oobe/answers.toml`** — base-owned L1 state, survives
reboots and flavor swaps. The OOBE runs on the base before flavor entry, so it reads
exactly what PRP wrote without any L2 bind mount.

```toml
[meta]
schema       = 1
flavor       = "arch"
install_done = true       # PRP install-phase stages applied
oobe_done    = false      # first-boot OOBE-phase stages applied  ← the first-boot marker

[answers]                 # every captured non-password field
flavor   = "arch"
init     = "openrc"
host     = "peacock"
user     = "emre"
desktop  = "XFCE"
dm       = "SDDM"
timezone = "Europe/Istanbul"
locale   = "en_US.UTF-8"

[stage_status]            # lets a re-launched runner skip done stages / resume after a crash
account = "done"
desktop = "pending"       # done | pending | skipped
```

- `meta.oobe_done == false` is what `peacock-init` checks to decide whether to run the OOBE before
  entering the flavor on a given boot.
- Passwords are **never** stored here. The OOBE account stage asks fresh and applies immediately.
- `stage_status` enables resume: a DE download that failed mid-stage leaves the stage `pending`,
  so the next OOBE run retries only it.

## Verifying a channel before publishing

`tools/verify-blueprints.py` parses every `blueprints/*/configure.toml` with
`tomllib`, loads the shared catalog, and checks that each catalog-bound field
(`desktop`, `login`) resolves for that flavor. A catalog entry with neither
`packages[flavor]` nor `native[flavor]` is reported as a warning (non-fatal):
the OOBE will hide it for that flavor, but the missing mapping should be added.
`tools/publish-blueprints.sh` runs the verifier before signing/uploading, signs
`catalog/desktops.toml` like the TOMLs, and skips `catalog/` when discovering
flavors for `--all`.
