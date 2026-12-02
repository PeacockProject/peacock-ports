# shellcheck shell=sh
# ncurses 6.5's configure sees GCC 15's C23 built-in bool and concludes it must
# not include <stdbool.h>. Its public curses.h then falls back to
# "#define bool NCURSES_BOOL" (unsigned char), which poisons every C++ standard
# header included after curses.h and breaks the ncurses C++ binding. Force the
# stdbool path so the header defines NCURSES_BOOL as bool instead of
# redefining bool itself.

configure() {
  cf_cv_header_stdbool_h=1 default_configure
}

# widec-only, like Arch: keep the unversioned -lncurses / -ltinfo names
# pointing at the wide library so autotools consumers (readline, bash) that
# probe for the classic names link without a separate termlib split.
package() {
  default_install
  ln -sfn libncursesw.so "$pkgdir/usr/lib/libncurses.so"
  ln -sfn libncursesw.so "$pkgdir/usr/lib/libtinfo.so"
}
