bin/open_windows: open_windows.c | bin
	clang -std=c99 -O2 $< -o $@ -F/System/Library/PrivateFrameworks -framework SkyLight -framework CoreFoundation

bin:
	mkdir bin
