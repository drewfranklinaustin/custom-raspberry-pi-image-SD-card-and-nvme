# pidroid starter
On a 64-bit Raspberry Pi OS:

    sh check-pi.sh
    make test        # expect: answer() = 42

The test library is built with the Pi's own gcc, not the Android NDK.
This is a loader exercise; it does not run APKs. Only load files you trust.
Do not copy the native `loader` or `libanswer.so` build artifacts between
different architectures. `make test` checks that it is running on ARM64.

To prepare Android's runtime from a Waydroid system image:

    sudo ./setup-rootfs.sh /var/lib/waydroid/images/system.img
    ./run-java.sh

The setup script mounts the system and runtime APEX read-only. The runtime
image must match the Android binaries and libraries used by the DEX file.
