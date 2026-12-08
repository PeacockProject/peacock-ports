# pkgd — authenticated genmirror rebuild endpoint

`pkgd` lets a maintainer trigger a rebuild of a genmirror repository by sending
a literal HTTP `UPDATE` request to a package URL. It authenticates the caller
against Authentik, checks membership in `peacock-maintainers`, and writes a job
to a small SQLite queue. A host-side worker (`pkg-worker`) claims jobs one at a
time, builds and signs the artifacts, and publishes them back into the static
tree served by Caddy.

Two lanes share the queue:

- **feather** (`/<channel>/<arch>/[package]`) builds PeacockOS `.feather`
  packages in a bwrap sandbox over the normalized feather rootfs.
- **native** (`/native/<flavor>/<channel>/<arch>/[target]`) builds the
  flavor's own distro packages (`.pkg.tar.zst`, `.apk`, `.deb`, `.rpm`,
  `.xbps`) with `peacock build-native` in that flavor's chroot, signs them with
  the distro key, and regenerates the repo metadata.

The container never builds anything and never has access to a signing key. It
only authorises, validates the target path, and enqueues.

> **2026-12-02:** the Arch/ALARM `feather-jail` lane was removed. Feather builds
> run only in the bwrap sandbox against a normalized PeacockOS feather rootfs.
>
> **2026-12-06:** the native producer is back as a second job kind. It builds
> in per-flavor chroots and publishes under `/native/`, separately from the
> feather tree.

```
maintainer ──UPDATE──▶ Caddy ──▶ pkgd (container) ──▶ SQLite queue
                                                        │
                                      pkg-worker (host) │
                                        ┌───────────────┴───────────────┐
                                        ▼                               ▼
                            bwrap sandbox (feather rootfs)   distro chroot (native)
                                        │                               │
                                        └───────────────┬───────────────┘
                                                        ▼
                                  rsync --delay-updates ──▶ live genmirror tree
```

## Layout

This directory contains the source of the three daemon/worker files:

| File | Role |
| --- | --- |
| `pkgd.py` | HTTP daemon: Authentik auth, path validation, job enqueue/status. |
| `worker.py` | Host-side queue consumer: build, sign, publish. |
| `jobqueue.py` | Shared SQLite schema and queue operations. |

`pkg-worker` and `pkg-worker.initd` are the host wrapper and OpenRC unit used
on `lijiang_ts`. They are examples: adjust paths if the deployment layout
changes.

## HTTP API

All authenticated endpoints require an Authentik **API token**:

```http
Authorization: Bearer <token>
```

### Trigger a rebuild

```http
UPDATE /<channel>/<arch>/[package]
```

The optional JSON body pins the exact commit the worker must build:

```json
{"ref": "075be4fa41f7d875cd818fa333f518d03caa6ab8"}
```

`ref` is a 7-40 character hexadecimal commit id. The worker fetches it from
the `origin` of `PEACOCK_PORTS_DIR` and builds in a detached worktree, then
removes the worktree. Omitting it builds the worker's current checkout.

Examples:

```sh
# Rebuild one archive
curl -X UPDATE -H "Authorization: Bearer $TOKEN" \
  https://genmirror.peacockos.org/edge/aarch64/zig-0.15.2-1-x86_64.feather

# Build the port's current version even if no archive exists yet
curl -X UPDATE -H "Authorization: Bearer $TOKEN" \
  -d '{"ref":"'$GITHUB_SHA'"}' \
  https://genmirror.peacockos.org/edge/aarch64/prp-oppo-a16

# Reindex only (empty target)
curl -X UPDATE -H "Authorization: Bearer $TOKEN" \
  https://genmirror.peacockos.org/edge/aarch64/
```

A feather target ending in `.feather` (or `.feather.sig`) rebuilds that
archive. A bare lowercase package name builds that port's current version; if
the archive is not published yet, the worker resolves the port from the name.
A feather directory, `index.toml`, `index.toml.sig`, or an empty target
rebuilds no package and only regenerates/signs the index.

When the package name starts with `prp-` or `minkernel-`, the worker also runs
`tools/publish-images.py` after publishing the feather archive, refreshing the
signed `/edge/images/` tree.

The only active device channel is `edge`; the old `peacock` and `stable`
trees were removed from genmirror on 2026-12-08. Supported feather build
arches are `aarch64` and `x86_64`.

### Trigger a native rebuild

```http
UPDATE /native/<flavor>/<channel>/<arch>/[target]
```

The flavor is one of `arch`, `alpine`, `debian`, `kali`, `fedora`, `opensuse`,
or `void`. The channel is `edge`. The arch is the repository spelling, which
must match the flavor:

| Flavor | Repo arch | Package format |
| --- | --- | --- |
| `arch` | `aarch64` | `.pkg.tar.zst` |
| `alpine` | `aarch64` | `.apk` |
| `debian`, `kali` | `arm64` | `.deb` |
| `fedora`, `opensuse` | `aarch64` | `.rpm` |
| `void` | `aarch64` | `.xbps` |

Every native build targets `aarch64`; Debian and Kali spell it `arm64` in the
URL. The worker maps both to the builder arch `aarch64`.

An empty target rebuilds every port whose `package.toml` has a `[native]`
table for that flavor. A package name rebuilds one package; an artifact
filename (for example `peacock-mobile-de_1.0.0-1_all.deb`) resolves to its
package. Each run reindexes the whole repo after adding the new artifact.

```sh
# Rebuild every native package for Debian
curl -X UPDATE -H "Authorization: Bearer $TOKEN" \
  https://genmirror.peacockos.org/native/debian/edge/arm64/

# Rebuild one Arch package at a pinned ports commit
curl -X UPDATE -H "Authorization: Bearer $TOKEN" \
  -d '{"ref":"'$GITHUB_SHA'"}' \
  https://genmirror.peacockos.org/native/arch/edge/aarch64/peacock-mobile-de
```

Native jobs are serialized with feather jobs by the single worker. The worker
refreshes its staging tree from the live repo before building, so a
single-package rebuild keeps every other published artifact.

### Status and health

```http
GET /_update/health
GET /_update/whoami
GET /_update/jobs[?limit=N&status=queued|running|succeeded|failed]
GET /_update/jobs/<uuid>[?log=1]
```

`/_update/health` is unauthenticated so Caddy/Compose can probe it. The other
`/_update/*` endpoints require a token and group membership. Job records
include `status_url`, timestamps, the requesting user, the result JSON, and
(when `log=1`) the tail of the job log.

### Response codes

| Code | Meaning |
| --- | --- |
| `202` | New job queued. |
| `200` | An identical queued/running job already exists; returned with `deduplicated: true`. |
| `401` | Missing, invalid, expired, or non-API token. |
| `403` | Valid token, but the user is not in `peacock-maintainers`. |
| `404` | Path does not match a feather or native repository layout. |
| `411` | Chunked request body. |
| `413` | Request body larger than the small JSON options limit. |
| `422` | Unsupported channel/target, invalid `ref`, or unknown request option. |
| `503` | Authentik is unreachable. |

Jobs for the same `(kind, flavor, channel, arch, target, ref)` are deduplicated
while queued or running. Different refs therefore queue independently; jobs
created before ref pinning have `ref = ''`. Builds are serialized by the single
worker.

## Authentication

`pkgd` validates tokens with:

```http
GET http://authentik-server:9000/api/v3/core/users/me/
Authorization: Bearer <token>
```

It then checks that the returned `user.groups[]` contains
`peacock-maintainers` (group UUID `29efe3cf-6c0f-4de1-b627-1bed5bf9c185`).

Create tokens in the Authentik admin UI under **Directory → Tokens**. The
token **must** be created with `intent = "api"`. Authentik's model default is
`verification`, and those tokens are rejected by `/users/me/` with `401`.

If a token is created from the Django shell, set the intent explicitly and
mark it non-expiring so Authentik's token cleanup does not delete the
long-lived CI token:

```python
from authentik.core.models import Token, User

user = User.objects.get(username="Emre")
token = Token.objects.create(
    user=user,
    identifier="pkgd-emre",
    intent="api",
    expiring=False,
    description="genmirror UPDATE endpoint",
)
print(token.key)
```

Positive and forbidden auth results are cached for 60 seconds
(`PKGD_AUTH_CACHE_SECONDS`). Invalid tokens are never cached. After deleting a
token, restart `pkgd` (or wait out the TTL) before expecting `401`.

## Host deployment

### Paths on `lijiang_ts`

| Path | Purpose |
| --- | --- |
| `/home/tiel/peacock/peacock-builder` | Build root (`PKGD_ROOT`). |
| `/home/tiel/peacock/peacock-builder/service` | Deployed `pkgd.py`, `worker.py`, `jobqueue.py`; mounted read-only at `/app` in the container. |
| `/home/tiel/peacock/peacock-builder/bin` | `ftr`, `peacock`, `peacock-native`, and the `pkg-worker` wrapper. |
| `/home/tiel/peacock/peacock-builder/repo/peacock-ports-feather` | Working checkout (`PEACOCK_PORTS_DIR`); the worker fetches refs here. |
| `/home/tiel/peacock/peacock-builder/state/pkgd.sqlite` | Shared job queue (`PKGD_DB`). |
| `/home/tiel/peacock/peacock-builder/state/logs` | Per-job logs. |
| `/home/tiel/peacock/peacock-builder/state/worktrees` | Detached per-ref ports worktrees; removed after each job. |
| `/home/tiel/peacock/peacock-builder/state/pkg-worker.log` | Worker service log. |
| `/home/tiel/peacock/peacock-builder/out` | Staging trees; published from here. |
| `/home/tiel/peacock/peacock-builder/keys` | Signing keys; never commit. |
| `/home/tiel/peacock/peacock-builder/feather` | Feather build staging root (`PKGD_FEATHER_ROOT`). |
| `/home/tiel/peacock/peacock-builder/feather/peacock` | Feather work dir (`PKGD_FEATHER_WORK`); keeps the literal `/peacock/` segment and is the sandbox `work_dir`. |
| `/home/tiel/peacock/peacock-builder/peacock-var/rootfs-feather/aarch64` | Installed aarch64 feather rootfs. |
| `/home/tiel/peacock/peacock-builder/peacock-var/rootfs-feather/x86_64` | Installed x86_64 feather rootfs (host-arch cross builds). |
| `/home/tiel/peacock/peacock-builder/state/peacock-sandbox.json` | Peacock config for sandbox builds; the worker rewrites it with `work_dir=FEATHER_WORK`. |
| `/home/tiel/peacock/peacock-builder/state/peacock-native.json` | Peacock config for native builds; the worker rewrites it with `work_dir=NATIVE_WORK`. |
| `/home/tiel/peacock/peacock-builder/native/peacock` | Native build work dir (`PKGD_NATIVE_WORK`); rootfs trees live in `native-root/<flavor>/<arch>`. |
| `/home/tiel/peacock/peacock-builder/out/native` | Native staging trees (`PKGD_NATIVE_OUT`), seeded from the live repo. |
| `/home/tiel/peacock/peacock-builder/out/native-build` | Per-job `build-native` output (`PKGD_NATIVE_BUILD`). |
| `/home/tiel/peacock/peacock-builder/keys/native` | Native signing keys (`PKGD_NATIVE_KEYS`); see below. |
| `/home/tiel/peacock/peacock-services/caddy/config/genmirror` | Live Caddy tree (`PKGD_LIVE`). |
| `/home/tiel/peacock/peacock-services/stack` | Compose stack and Caddyfile. |

`PKGD_FEATHER_WORK` must contain a literal `/peacock/` segment because Peacock
rejects work dirs that do not. The deployment uses
`/home/tiel/peacock/peacock-builder/feather/peacock`.

### Build dependencies

A feather build installs the port's declared `build_deps` with the rootfs's
own `/usr/bin/ftr` immediately before the build script runs. The rootfs
`/etc/feather/feather.conf` and keyring are the only repository and trust
authority; there is no separate build-dependency repository, URL, name, or
pubkey flag. Installs land in the per-build overlay, never in the rootfs
lower. `build_dep_packages` (local PeacockOS ports) are still built
recursively in their own sandboxes and installed as `.feather` artifacts. See
`Peacock/docs/design/peacockos-build-environment.md` section 9.2.

### Container

`pkgd` runs on the Compose `web` network as uid/gid `1000:1000`, with a
read-only root filesystem and only the service source plus `/state` mounted:

```yaml
pkgd:
  image: docker.io/library/python:3.13-alpine
  restart: unless-stopped
  networks: [web]
  user: "1000:1000"
  read_only: true
  environment:
    PYTHONDONTWRITEBYTECODE: "1"
    PKGD_DB: /state/pkgd.sqlite
    AUTHENTIK_URL: http://authentik-server:9000
    PKGD_GROUP: peacock-maintainers
    PKGD_GROUP_ID: 29efe3cf-6c0f-4de1-b627-1bed5bf9c185
    PKGD_LISTEN: 0.0.0.0:8080
    PKGD_LOG_HOST_ROOT: /home/tiel/peacock/peacock-builder/state
    PKGD_LOG_ROOT: /state
  volumes:
    - /home/tiel/peacock/peacock-builder/service:/app:ro
    - /home/tiel/peacock/peacock-builder/state:/state
  tmpfs:
    - /tmp:size=16m
  command: ["python3", "/app/pkgd.py"]
  healthcheck:
    test: ["CMD-SHELL", "wget -qO- http://127.0.0.1:8080/_update/health >/dev/null || exit 1"]
    interval: 15s
    timeout: 5s
    retries: 4
    start_period: 5s
  depends_on: [authentik-server]
```

Run Compose from `/home/tiel/peacock/peacock-services/stack` with `sudo`; `.env`
is root-only.

### Caddy

The `UPDATE` method and `/_update/*` must reach `pkgd` **before** the static
file server. `route` preserves directive order:

```caddyfile
genmirror.peacockos.org {
	route {
		@update method UPDATE
		reverse_proxy @update pkgd:8080

		@pkgd path /_update/*
		reverse_proxy @pkgd pkgd:8080

		root * /config/genmirror
		file_server browse
	}
}
```

All normal `GET` requests continue to be served from the live tree. Validate
and reload Caddy after editing:

```sh
cd /home/tiel/peacock/peacock-services/stack
sudo docker compose exec -T caddy caddy validate --config /etc/caddy/Caddyfile
sudo docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile
```

### Worker

Install the wrapper and unit, then enable the service:

```sh
install -m 0755 pkg-worker /home/tiel/peacock/peacock-builder/bin/pkg-worker
sudo install -m 0755 pkg-worker.initd /etc/init.d/pkg-worker
sudo rc-update add pkg-worker default
sudo /etc/init.d/pkg-worker start
```

The worker runs as `tiel`, not root. The chroot producers invoke `sudo` for
bind mounts, ownership fixes, and `chroot`; that account therefore needs the
appropriate passwordless sudo rules.

Sandbox rollout is controlled by the wrapper environment:

| Variable | Default | Meaning |
| --- | --- | --- |
| `PKGD_SANDBOX` | `1` in the installed wrapper | Use the bwrap path for eligible feather builds. Set `0` to force the jail (rollback). |
| `PKGD_SANDBOX_ROOTFS_DIR` | `$ROOT/peacock-var/rootfs` | Base dir containing `<host-arch>/` and `aarch64/` rootfs artifacts. |
| `PKGD_SANDBOX_CONFIG` | `$ROOT/state/peacock-sandbox.json` | Peacock config written at startup with `work_dir=$PKGD_FEATHER_WORK`. |
| `PKGD_NATIVE_BIN` | `$ROOT/bin/peacock-native` | `build-native` binary; must be executable. |
| `PKGD_NATIVE_WORK` | `$ROOT/native/peacock` | Native work dir; rootfs trees live under `native-root/`. |
| `PKGD_NATIVE_CONFIG` | `$ROOT/state/peacock-native.json` | Peacock config written at startup with `work_dir=$PKGD_NATIVE_WORK`. |
| `PKGD_NATIVE_KEYS` | `$ROOT/keys/native` | Native key tree. The worker refuses to start if a required key is missing. |
| `PKGD_NATIVE_OUT` | `$ROOT/out/native` | Native staging root, seeded from the live tree. |
| `PKGD_NATIVE_BUILD` | `$ROOT/out/native-build` | Per-job `build-native` output directory. |
| `PKGD_NATIVE_JOBS` | `4` | Parallel build width passed to `build-native --jobs`. |
| `PKGD_NATIVE_GPG_FPR` | `keys/native/gpg/fingerprint.txt` | Optional override for the native GPG fingerprint. |

The worker refuses to start with sandbox enabled if either rootfs artifact or
the generated config is missing. It also prefers the normalized rootfs trees
as jail lowers when they exist; the original chroots remain the fallback. Run
the worker unit tests after changing selection logic:

```sh
cd peacock-ports/tools/pkgd
python3 -m unittest -v test_worker.py
```

Deploying a source change:

```sh
install -m 0644 pkgd.py worker.py jobqueue.py \
  /home/tiel/peacock/peacock-builder/service/
install -m 0755 pkg-worker /home/tiel/peacock/peacock-builder/bin/pkg-worker
# Build the native CLI from the Peacock checkout, then install it:
(cd /home/tiel/peacock/peacock-builder/repo/Peacock && go build -o \
  /home/tiel/peacock/peacock-builder/bin/peacock-native ./cmd/peacock)
sudo docker compose restart pkgd
sudo /etc/init.d/pkg-worker restart
```

Provision the native keys once, under `$ROOT/keys/native/`:

```
keys/native/gpg/                         GPG home (peacock-native.gpg, .asc,
                                         RPM-GPG-KEY-peacock-native,
                                         fingerprint.txt)
keys/native/alpine/peacock-native.rsa    abuild key (+ .pub)
keys/native/void/peacock-native.rsa      PKCS#1 PEM (+ .plist)
```

The worker opens the queue directly, so `pkgd` and `pkg-worker` must see the
same `pkgd.sqlite`. The container sees it as `/state/pkgd.sqlite`; the host
sees `/home/tiel/peacock/peacock-builder/state/pkgd.sqlite`.

## Signing keys

Keys live only on the build host under `/home/tiel/peacock/peacock-builder/keys`.
They are never mounted into `pkgd`, and must never be committed.

| Artifact | Key | Notes |
| --- | --- | --- |
| Feather repo/package | `keys/genmirror/genmirror.sec` | Public key `genmirror.pub`; `ftr` reports key id `AB68740F45487FFA`. |
| Rootfs (per arch) | `keys/rootfs-aarch64/rootfs.key`, `keys/rootfs-x86_64/rootfs.key` | Never mounted into a build sandbox; only `peacock rootfs sign` uses them. |
| Arch native packages/repo | `keys/native/gpg/` | GPG keyring; fingerprint in `fingerprint.txt`. `repo-add --sign` signs the db and files databases. |
| Alpine native packages/index | `keys/native/alpine/peacock-native.rsa` (+ `.pub`) | `build-native --sign-key` signs each `.apk`; `abuild-sign` signs `APKINDEX.tar.gz`. |
| Debian/Kali native repo | `keys/native/gpg/peacock-native.asc` | `InRelease`/`Release.gpg` are produced on the host with the same GPG key. |
| Fedora/openSUSE native packages/repo | `keys/native/gpg/` | `rpmsign` signs each `.rpm` inside the chroot; the host signs `repodata/repomd.xml.asc`. |
| Void native packages/repo | `keys/native/void/peacock-native.rsa` (+ `.plist`) | `xbps-rindex -S` signs each `.xbps`; `-s --signedby` signs the index. The key must be PKCS#1 PEM. |

The public key is copied into the repo on every publish, and the device
verifies it against the blueprint's `[native].key_sha256` pin. The pins live in
`peacock-ports/blueprints/<flavor>/configure.toml`:

| Flavor | Key file | SHA-256 |
| --- | --- | --- |
| `arch` | `peacock-native.gpg` | `0ea89887bf0b981daea0d742dd9278c0314b87610c40594582c9ae43dc8ae9f6` |
| `alpine` | `peacock-native.rsa.pub` | `362827a1879edd3a5ffcaa5514021aa9ccba7c4d9d6f85f411108e9d8247fb92` |
| `debian`, `kali`, `fedora`, `opensuse` | `peacock-native.asc` / `RPM-GPG-KEY-peacock-native` | `d6c1914fd7186138c7fb6b878ab86885e30b81f546341070af3bf7d92a93fe3b` |
| `void` | `peacock-native.plist` | `ba15a2d5380a326bcd11c67ed8f07aa64a0cb1597d82e713a8b8f96c3da0f8a5` |

The worker refuses to publish when the staged key does not match the pin. Void
also requires a non-empty pin because `xbps` has no HTTPS-only trust mode; the
other flavors fall back to HTTPS-only when the pin is empty.

`ftr-sign` signatures are accepted by `ftr` (use `ftr sync` / `ftr install` to
verify). The `minisign` CLI rejects them with `Unsupported signature
algorithm`; that is expected.

## Build prerequisites and quirks

- **Feather builds use no distro chroots.** The Arch/ALARM and Alpine chroots,
  pacman keyrings, and `feather-jail` wrapper were removed on 2026-12-02. The
  feather lane requires only the two feather rootfs artifacts and
  `bin/peacock-feather`.
- **Native builds provision their own chroots.** `peacock build-native` creates
  `<NATIVE_WORK>/native-root/<flavor>/aarch64` from the flavor's install
  blueprint archive, installs the packager tooling (`[native]` essentials plus
  the port's `build_deps`), and builds there. The first job per flavor is slow;
  later jobs reuse the root. Fedora needs `rpm-sign`; openSUSE has no such
  package and gets `rpmsign` from `rpm`.
- Builds time out after 7200 seconds (`PKGD_BUILD_TIMEOUT`); the worker polls
  every 2 seconds (`PKGD_POLL_SECONDS`). On startup, jobs left `running` by a
  previous worker process are marked failed so they do not block the active
  uniqueness rule.

## Sandbox builds (bwrap)

Every build runs in an unprivileged `bwrap` sandbox over a normalized,
digest-checked feather rootfs. There is no flavor switch and no jail fallback;
the worker requires both rootfs artifacts at startup.

Ports with `build_dep_packages` stay on the sandbox path: Peacock builds each
local dependency recursively in its own sandbox and overlays the resulting
`.feather` onto the consumer. The worker logs the rootfs and staged dependency
list in the job log.

```
pkg-worker (tiel)
  └─ peacock-feather --config state/peacock-sandbox.json build-packages --sandbox
       ├─ build_dep_packages (one recursive sandbox each)
       │    └─ .feather installed into the consumer overlay upper
       └─ bwrap (user, PID, mount, IPC, UTS; --share-net)
            ├─ overlay rootfs (writes -> feather/peacock/sandbox/build-*/)
            ├─ /work = feather/peacock/build (per-build dirs only)
            ├─ build_deps installed by rootfs ftr, then build script
            └─ no host /usr, /etc, chroot, sudo, or signing keys
```

Rootfs selection follows Peacock's qemu decision:

| Build | Rootfs |
| --- | --- |
| cross (`use_qemu=false`, or a `cross_compile` prefix) | `rootfs/<host-arch>` (`x86_64` on `lijiang_ts`) |
| qemu (`use_qemu=true`, or a foreign target on auto) | `rootfs/<target-arch>` (`aarch64`) |

The sandbox needs `bwrap` 0.13.1 or newer (`--overlay-src`/`--overlay`),
unprivileged user namespaces, and overlayfs with `userxattr` support.

### Dependency staging

For a port with `build_dep_packages`, the pipeline prepares dependencies
before starting the consumer:

1. Resolve the local port (or the parent kernel port for a `-prp`
   subpackage).
2. Pick the dependency arch: explicit `target_arch` wins; a `c-toolchain`
   target artifact follows the consuming target; everything else follows the
   consuming build chroot.
3. Reuse the cached `.feather` if present, otherwise build the dependency in
   its own sandbox (recursively staging its own dependencies first) and package
   it into `feather/peacock/packages/<arch>/`.
4. Resolve the dependency rootfs by chroot arch. The worker passes the
   consumer rootfs; Peacock reuses it when its manifest arch matches, otherwise
   it uses the sibling `rootfs/<dep-arch>` artifact. A missing sibling fails
   the job.
5. Install each dependency `.feather` into the consumer's overlay by running
   `ftr install --root / --apps-prefix /apps --compat-prefix /compat
   --data-prefix /data` inside the same sandbox, with the artifact and the
   static `ftr` binary bound read-only and
   `FTR_DB_ROOT=/var/lib/feather`. `--root` only covers
   `layout = "system"`, so the layout prefixes pin non-system dependencies to
   the layout the sandbox root exposes. Package hooks run inside the sandbox,
   not on the host. Relative usr-merge links (`bin`, `sbin`, `lib`, `lib64`)
   are seeded into the overlay first so package files land in the merged
   `/usr` tree instead of shadowing rootfs symlinks.

`Builder.BuildPackageInSandbox` rejects a dependency-bearing package unless
the pipeline marks the dependencies as staged; this prevents a silent build
without its `build_dep_packages`.

The consumer's build invocation never runs a distro package manager. The
rootfs feather DB (lower plus overlay upper) is the installed-package
authority, and missing declared dependencies are installed with the rootfs
ftr into the same overlay. The rootfs lower is never modified.

### Rootfs artifacts

The worker consumes the installed feather rootfs artifacts under
`peacock-var/rootfs-feather/{aarch64,x86_64}`. They are built with
`peacock rootfs build` from the public signed repository, not from a distro
chroot, and are checked at worker startup. See
`Peacock/docs/design/peacockos-build-environment.md` sections 21.1 and 21.2.

Dependency architecture is explicit: an entry's own `target_arch` wins; a
`c-toolchain` target artifact follows the consuming target; everything else
follows the consuming build chroot (host tools in a cross build, unmarked
target libraries in a qemu build). A dependency that needs a chroot the
consumer does not provide fails instead of silently building host-arch
objects. This is what gives an aarch64 `lvm2` an aarch64 `libblkid.a` from its
`util-linux` build dep, and an aarch64 `wpa_supplicant` an aarch64 `libnl`
from its `libnl` build dep.

The sandbox does not expose the original chroots, host `/usr` or `/etc`, the
rootfs artifact directory, the package store, the sandbox state, or any
signing key. A `file://` repository named by the rootfs config is bound
read-only at the same absolute path so the rootfs ftr can install build
dependencies. The genmirror key is used by the worker after the sandbox
exits. Only `<work>/build` is writable on the host; build writes land in the
per-build overlay and are discarded, and the rootfs lower is never modified.

Residual risks are documented in `Peacock/docs/design/build-components.md`:
the sandbox shares the host network for dependency downloads, the shared
`/work` build root is writable across builds, and the rootfs provider is
trusted infrastructure.
Rollback: deploy the previous `worker.py` and previous rootfs artifact. The
removed Arch/ALARM chroots and `feather-jail` are not a supported fallback.

### Validated rollout (2026-11-29)

- `peacock-splash` (sandbox, cross, x86_64 rootfs) and `peacock-fb-logger`
  (sandbox, qemu, aarch64 rootfs) built and published.
- `wpa_supplicant` (`build_dep_packages: libnl`) ran through the sandbox,
  recursively built `libnl`, overlaid it onto the consumer, and published.
  Both resulting binaries are statically linked aarch64 ELF.
- A throwaway work tree with no cached `libnl` forced a fresh recursive
  dependency build; it succeeded and left no sandbox state dirs behind.
- Overlay usr-merge seeding was validated with unit tests and a synthetic
  `.feather` writing through `/sbin` and `/lib`.
- A synthetic dependency with a `pre-install.sh` hook confirmed hooks run
  inside the sandbox: the hook wrote to the overlay (the consumer build saw
  it) and its host-path write left no host file.
- `lvm2` (`build_dep_packages: util-linux`) was validated earlier through the
  jail, built an aarch64 util-linux static archive and `dmsetup.static`, then
  signed, indexed, and published.
- `ftr sync` plus `ftr install --root` verified the live index and the lvm2
  artifact with the genmirror key (`AB68740F45487FFA`).
- Both rootfs artifacts still pass `peacock rootfs verify`; sandbox builds did
  not modify them.

### Final review validation (2026-11-30)

- The writable bind is now only `<work>/build`, not the whole host work tree.
  A synthetic `bind-probe` package confirmed `/work` contains only its build
  dir: `rootfs`, `packages`, `sandbox`, `logs`, and `distro-cache` are absent,
  no write-through reached the host, and the per-build sandbox state dir was
  empty afterwards.
- The cross-build `ARCH` fix was validated with `peacock-init` for aarch64
  (`use_qemu=false`) against the x86_64 rootfs. The log reported `ARCH=arm64`
  and `GOARCH=arm64`; `files/sbin/peacock-init` in the artifact is a
  statically linked ELF64 AArch64 executable.
- The deployed binary (SHA-256 `c9a820a3…`) carries both fixes. A direct
  sandbox `wpa_supplicant` build completed with the bind-only binary
  (`50ec60d6…`) and left no sandbox state. Full verification still matches both rootfs digests
  (`244b4035…`, `80374cf8…`).

## Publishing

The worker stages into `out/` seeded from the live tree (excluding `*.bak*`),
builds, signs, and publishes with `rsync --delay-updates`:

1. Package files and public keys first.
2. The index and its signature last.

That ordering prevents clients from seeing an index that references files
which have not landed yet. Old package files and `.bak-*` copies may remain in
the live tree; they are excluded from the staging copy and are not indexed.

After the signed index is live, the worker deletes the build tree of every
artifact it published (`feather/peacock/build/<name>-<version>-<arch>`).
`peacock-feather` only wipes a tree when the same package-version-arch is
rebuilt, so without this step they accumulate one per version. A build that
fails keeps its tree for debugging until that version is rebuilt; there is no
other garbage collection for build dirs.

Native publishing follows the same rule. The worker refreshes staging from the
live tree, builds into a separate output dir, signs and verifies the key pin,
then rsyncs packages first and metadata/key last. Alpine publishes the index
and arch packages under `native/alpine/edge/aarch64/` and noarch packages under
`native/alpine/edge/noarch/`; `mobile.sh` points `apk` at the channel root.
Every other flavor keeps the arch directory as the repo root. The feather
index is regenerated with `ftr index` and signed with `ftr-sign`.

## Operations

```sh
# Container and queue health
sudo docker compose ps pkgd
curl -fsS https://genmirror.peacockos.org/_update/health

# Worker status and log
sudo /etc/init.d/pkg-worker status
tail -f /home/tiel/peacock/peacock-builder/state/pkg-worker.log

# Queue counts / recent jobs (needs a maintainer token)
curl -H "Authorization: Bearer $TOKEN" \
  https://genmirror.peacockos.org/_update/jobs?limit=10
```

Per-job logs are written to
`/home/tiel/peacock/peacock-builder/state/logs/job-<id>-<uuid>.log`; the API returns
the tail with `?log=1`. The worker stores absolute host paths, so the
container maps them from `PKGD_LOG_HOST_ROOT` to `PKGD_LOG_ROOT` before
reading.

To empty the queue during maintenance, stop `pkg-worker` first, delete the
rows (or the database), and restart the worker. The daemon recreates the
schema on startup.

## Security notes

- The `pkgd` container is read-only, runs unprivileged, and sees no keys.
- The worker is not network-reachable; it only polls the local queue and makes
  outbound build/download connections.
- Do not make `ftr` setuid or give it file capabilities.
- Do not commit signing keys, build state, tokens, or the SQLite queue.
