CC ?= gcc
CFLAGS = -O2 -Wall -Wextra

.PHONY: test imports check-arm64 clean

check-arm64:
	@case "$$(uname -m)" in aarch64|arm64) : ;; \
	 *) echo "make test requires an ARM64 loader and shared library; this host is $$(uname -m)" >&2; exit 1 ;; \
	esac

test: check-arm64
	$(MAKE) clean
	$(MAKE) loader libanswer.so
	./loader ./libanswer.so answer

loader: loader.c
	$(CC) $(CFLAGS) -o $@ $<

libanswer.so: answer.c
	$(CC) $(CFLAGS) -shared -fPIC -nostdlib -Wl,--hash-style=sysv -Wl,-z,max-page-size=16384 -o $@ $<

libhello.so: hello.c
	clang --target=aarch64-linux-android29 -O2 -Wall -Wextra -shared -fPIC -nostdlib -fuse-ld=lld -Wl,--hash-style=sysv -Wl,-z,max-page-size=16384 -o $@ $<

imports: check-arm64
	$(MAKE) clean
	$(MAKE) loader libhello.so
	./loader ./libhello.so answer

clean:
	rm -f loader libanswer.so libhello.so

BIONIC_LIB ?= $(HOME)/.local/state/pidroid/system-img/system/apex/com.android.runtime/lib64/bionic
JNI_INC ?= /usr/lib/jvm/java-21-openjdk-arm64/include

jni: check-arm64
	$(CC) $(CFLAGS) -shared -fPIC -nostdlib -I$(JNI_INC) -I$(JNI_INC)/linux \
	  -Wl,--hash-style=sysv -Wl,-z,max-page-size=16384 -Wl,--no-as-needed \
	  -L$(BIONIC_LIB) -lc -lm -ldl -o libbridge.so bridge.c
	javac -d . NativeBridge.java
	d8 --output . NativeBridge.class
	mv classes.dex NativeBridge.dex
	rm -f NativeBridge.class
