# shellcheck shell=sh
# armv7 hard-float kernel cross compiler. The arch/fpu defaults match the
# device kernels' Triple; CFLAGS can still override them per call.
cross_libc=glibc
cross_triple=arm-linux-gnueabihf
cross_gcc_configure_args="--with-arch=armv7-a --with-fpu=vfpv3-d16 --with-float=hard"
