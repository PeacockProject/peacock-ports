# shellcheck shell=sh
# meson — pure-Python package. Install it into the target interpreter's
# site-packages directly so the package does not need pip, a build backend,
# or network access during the bootstrap.

package() {
  python3 -m compileall -q mesonbuild
  # Pin the sysconfig base to /usr. During a host-build the seed interpreter
  # lives below the seed root, so an unqualified sysconfig.purelib would be
  # /var/tmp/.../sysroot/usr/lib/... and the package would install that whole
  # path below $pkgdir. Every real build sees the interpreter at /usr/bin and
  # gets the same answer.
  site="$(python3 -c 'import sysconfig; v={"base":"/usr","platbase":"/usr","installed_base":"/usr","installed_platbase":"/usr"}; print(sysconfig.get_path("purelib", vars=v))')"
  install -d "$pkgdir$site"
  cp -a mesonbuild "$pkgdir$site/"
  install -Dm755 meson.py "$pkgdir/usr/bin/meson"
}
