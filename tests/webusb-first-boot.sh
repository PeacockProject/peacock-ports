#!/bin/sh
# Exercise the real bridge connector before pairing or internet sharing.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cc -pthread -x c -o "$tmp/check" - <<'C'
#define PROTOCOL 2
#define main bridge_main
#include "base/peacock-oobe/webusb.c"
#undef main
#include <assert.h>
int main(void) {
  int server = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(4242)};
  inet_pton(AF_INET, "172.16.42.1", &addr.sin_addr);
  assert(bind(server, (struct sockaddr *)&addr, sizeof addr) == 0);
  assert(listen(server, 1) == 0);
  assert(connect_service() >= 0);
}
C
# Run only the startup code before configfs, keeping logs and locks local.
sed -e '/^G=/,$d' -e "s|/run/|$tmp/|g" base/peacock-netdbg/peacock-netdbg.sh > "$tmp/start"
unshare -Urn sh -ec '
  ip link add usb0 type dummy
  ip addr add 172.16.42.1/24 dev usb0
  ip link set usb0 up
  sh "$1/start"
  timeout 2 "$1/check"
' sh "$tmp"
