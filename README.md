# pidroid starter
On a 64-bit Raspberry Pi OS:

    sh check-pi.sh
    make test        # expect: answer() = 42

The test library is built with the Pi's own gcc, not the Android NDK.
This is a loader exercise; it does not run APKs. Only load files you trust.
Do not copy the native `loader` or `libanswer.so` build artifacts between
different architectures. `make test` checks that it is running on ARM64.

Build and install the PiDroid Debian package on 64-bit Raspberry Pi OS:

    ./build-deb.sh
    sudo apt install ./dist/pidroid_0.1.1_arm64.deb

Use `pidroid help` to see the installed commands. To prepare Android's
runtime from a Waydroid system image and run the included sample:

    pidroid setup /var/lib/waydroid/images/system.img
    pidroid java

Setup uses `sudo` only for read-only mounts and stores state under the current
user's state directory. To run another DEX file, use `pidroid java app.dex Main`.
The runtime image must match the Android binaries and libraries used by the DEX.

To diagnose and apply the reversible Waydroid network/cgroup prerequisites:

    sudo pidroid waydroid-fix

The helper backs up files before changing them and never reboots automatically.
Use `sudo pidroid waydroid-fix --dry-run` to preview its actions.
