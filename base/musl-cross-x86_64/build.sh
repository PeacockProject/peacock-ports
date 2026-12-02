# shellcheck shell=sh
# Host-native bootstrap musl cross compiler. This is the one that installs the
# unqualified /usr/bin/musl-gcc and musl-g++ wrappers on x86_64 repositories.
cross_libc=musl
cross_triple=x86_64-linux-musl
cross_gcc_configure_args=""
