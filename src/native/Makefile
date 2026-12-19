# Independent of the desktop build graph and its dependency discovery.
out := ../../zig-out/native-scene
xml := $(shell pkg-config --variable=pkgdatadir wayland-protocols)/stable/xdg-shell/xdg-shell.xml
libs := wayland-server pixman-1
server := $(out)/rediwm-native-headless
.PHONY: all
all: $(server)

$(server): ../native_headless.zig ../platform/clock.zig $(out)/server.o $(out)/xdg.o Makefile
	zig build-exe ../native_headless.zig $(out)/server.o $(out)/xdg.o -lc $(shell pkg-config --libs $(libs)) -femit-bin=$@

$(out)/server.o: server.c ../surface_layout.h $(out)/xdg-server.h Makefile
	$(CC) -std=c11 -Wall -Wextra -Werror -Wno-unused-parameter $(CFLAGS) -I.. -I$(out) $(shell pkg-config --cflags $(libs)) -c $< -o $@

$(out)/xdg.o: $(out)/xdg.c
	$(CC) $(CFLAGS) $(shell pkg-config --cflags wayland-server) -c $< -o $@

$(out):
	mkdir -p $@
$(out)/xdg-%.h: $(xml) | $(out)
	wayland-scanner $*-header $< $@
$(out)/xdg.c: $(xml) | $(out)
	wayland-scanner private-code $< $@
