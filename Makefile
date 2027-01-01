CC ?= gcc
CFLAGS = -O2 -Wall -Wextra

test: loader libanswer.so
	./loader ./libanswer.so answer

loader: loader.c
	$(CC) $(CFLAGS) -o $@ $<

libanswer.so: answer.c
	$(CC) $(CFLAGS) -shared -fPIC -nostdlib -Wl,--hash-style=sysv -Wl,-z,max-page-size=16384 -o $@ $<

libhello.so: hello.c
	clang --target=aarch64-linux-android29 -O2 -Wall -Wextra -shared -fPIC -nostdlib -fuse-ld=lld -Wl,--hash-style=sysv -Wl,-z,max-page-size=16384 -o $@ $<

imports: loader libhello.so
	./loader ./libhello.so answer
