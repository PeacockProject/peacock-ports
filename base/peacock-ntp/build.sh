# shellcheck shell=sh
# peacock-ntp ships only a static script; no compile. package() installs it into
# $pkgdir. (The builder copies top-level port files into the chroot, so the
# payload lives at the port root.)
build() { :; }

package() {
  install -Dm755 peacock-ntp.sh "$pkgdir/sbin/peacock-ntp"
}
