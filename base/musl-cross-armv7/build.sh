# shellcheck shell=sh
# armv7 hard-float musl cross compiler. Static recovery tools use -static;
# the sysroot also carries shared musl for ports that need it.
cross_libc=musl
cross_triple=arm-linux-musleabihf
cross_gcc_configure_args="--with-arch=armv7-a --with-fpu=vfpv3-d16 --with-float=hard"
