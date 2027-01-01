# pidroid starter
On a 64-bit Raspberry Pi OS:

    sh check-pi.sh
    make test        # expect: answer() = 42

The test library is built with the Pi's own gcc, not the Android NDK.
This is a loader exercise; it does not run APKs. Only load files you trust.
Next: build answer.c with the Android NDK, then add imports and Bionic.
