#!/bin/bash
# Pass native static dropbear and sftp-server binaries to test SSH and scp.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/sbin"
cc -DSFTP_SERVER='"/root/sftp-server"' -DDROPBEAR_PATH='"./dropbear"' -Wall -Wextra -Werror -static -o "$tmp/sbin/peacock-devssh" base/peacock-netdbg/devssh.c
bp_fail() { echo "$*" >&2; exit 1; }
for config in blueprints/*/configure.toml; do
    dir=${config%/*}
    flavor=${dir##*/}
    ROOT="$tmp/flavors/$flavor"
    flag="$tmp/var/lib/peacock/oobe/$flavor/dev-mode"
    python3 - "$config" <<'PY'
import sys, tomllib
with open(sys.argv[1], 'rb') as f:
    stage, = (s for s in tomllib.load(f)['stage'] if s['id'] == 'devmode')
field, = stage['field']
assert stage['script'] == 'devmode.sh'
assert (field['key'], field['type'], field['default']) == ('dev_mode', 'toggle', 'false')
PY
    unset ANS_dev_mode
    . "$dir/devmode.sh"
    test ! -e "$flag"
    ANS_dev_mode=true
    . "$dir/devmode.sh"
    test "$(cat "$flag")" = enabled
    ANS_dev_mode=false
    . "$dir/devmode.sh"
    test ! -e "$flag"
done
if [ -z "${1:-}" ]; then
    echo "Blueprints passed. Supply a static Dropbear binary to test both logins."
    exit 0
fi
cp "$1" "$tmp/dropbear"
if [ -n "${2:-}" ]; then cp "$2" "$tmp/sftp-server"; fi
cd "$tmp"
# Disposable network, mount, and PID namespaces. Map subordinate IDs so
# Dropbear can call setgroups. No host interfaces or account files are changed.
timeout 20 unshare --map-auto -Urnmpf --mount-proc bash -eu <<'TEST'
mount -t tmpfs tmpfs /root
if [ -x ./sftp-server ]; then cp ./sftp-server /root/; fi
mkdir etc
cp /etc/{passwd,group,shells,protocols,services,nsswitch.conf} etc/
mount --bind etc /etc
ip link set lo up
ip link add usb0 type veth peer name host0
unshare -n sleep 60 &
client=$!
sleep .1
ip link set host0 netns "$client"
ip addr add 172.16.42.1/24 dev usb0
ip link set usb0 up
nsenter -t "$client" -n ip addr add 172.16.42.20/24 dev host0
nsenter -t "$client" -n ip link set host0 up
ip link add wlan0 type veth peer name peer0
unshare -n sleep 60 &
other=$!
sleep .1
ip link set peer0 netns "$other"
ip addr add 192.0.2.1/24 dev wlan0
ip link set wlan0 up
nsenter -t "$other" -n ip addr add 192.0.2.2/24 dev peer0
nsenter -t "$other" -n ip link set peer0 up
nsenter -t "$other" -n ip route add 172.16.42.1 via 192.0.2.1
unshare -mpf --mount-proc sh -c 'mount -t tmpfs tmpfs /root; touch /root/flavor; exec sleep 60' &
parent=$!
sleep .2
guest=$(pgrep -P "$parent")
./sbin/peacock-devssh "$guest" namespace &
sleep .4
for port in 2222 22; do
    # A local connection must not be able to log in as root.
    if ssh -nq -F /dev/null -o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -p "$port" root@172.16.42.1 true; then exit 1; fi
    # Traffic routed to the same IP via wlan0 must fail.
    if nsenter -t "$other" -n timeout 2 bash -c "exec 3<>/dev/tcp/172.16.42.1/$port" 2>/dev/null; then exit 1; fi
    result=$(nsenter -t "$client" -n ssh -nq -F /dev/null -o BatchMode=yes -o ConnectTimeout=4 \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p "$port" root@172.16.42.1 \
        'test "$(id -u)" = 0 && ! grep -q "^root::" /etc/passwd || exit 1
         if test -e /root/flavor; then echo flavor; else echo base; fi')
    if [ "$port" = 22 ]; then test "$result" = flavor; else test "$result" = base; fi
    echo "USB $port reached $result"
    if [ -x ./sftp-server ]; then
        transfer=(nsenter -t "$client" -n scp -q -F /dev/null -o BatchMode=yes
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -P "$port")
        printf 'USB %s\n' "$result" > input
        "${transfer[@]}" input root@172.16.42.1:/root/transfer
        "${transfer[@]}" root@172.16.42.1:/root/transfer output
        cmp input output
        if [ "$port" = 22 ]; then grep -q 'USB base' /root/transfer; fi
        echo "SFTP round trip passed on $port"
    fi
done
TEST
