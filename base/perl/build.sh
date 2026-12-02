# shellcheck shell=sh
# perl — ./Configure is perl's own configurator, not autotools, so this is a
# raw port. The base layer owns /usr, so configure with the /usr prefix and
# install into $pkgdir via DESTDIR; the stage tree is $pkgdir/usr/... and
# feather overlays it at /. (prepare() already extracted.)

build() {
  # No man pages: the bootstrap host may not have pod2man, and the build
  # rootfs only needs perl itself. Pass the compiler through explicitly:
  # Configure does not read $CC from the environment, and a bare `cc` would
  # bypass the host-build seed sysroot and compile against the host libc.
  # Relocatable @INC: the host-build seed perl lives below the seed root,
  # but its compiled-in @INC is /usr/lib/perl5/... (correct only once the
  # tree is a rootfs). userelocatableinc makes @INC relative to the perl
  # binary, so seed tools such as openssl's Configure find strict.pm and the
  # rest both during the bootstrap and at runtime.
  ./Configure -des -Dprefix="/usr" -Dcc="${CC:-cc}" \
    -Duserelocatableinc -Dman1dir=none -Dman3dir=none
  make -j"${jobs:-1}"
}

package() {
  # install.perl is the runtime payload (binary, modules, pods, scripts)
  # without installman. `make install` always runs installman, and Perl's
  # Configure represents "no man dirs" as a single space, so installman
  # falls back to --destdir and writes 950+ man pages named *.0 directly
  # into $pkgdir. The build rootfs does not need man pages.
  make install.perl DESTDIR="$pkgdir"
}
