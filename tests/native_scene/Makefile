# Standalone so even configuring this test needs no compositor dependencies.
out := ../../zig-out/native-scene
xml := $(shell pkg-config --variable=pkgdatadir wayland-protocols)/stable/xdg-shell/xdg-shell.xml
libs := wayland-server wayland-client pixman-1
generated := $(out)/xdg-client.h $(out)/xdg-server.h $(out)/xdg.c

.PHONY: smoke
smoke: $(out)/smoke
	$<

$(out)/smoke: server.c client.c ../../src/surface_layout.h $(generated) Makefile
	$(CC) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -UNDEBUG -I../../src -I$(out) \
		server.c client.c $(out)/xdg.c $(shell pkg-config --cflags --libs $(libs)) -o $@

$(out):
	mkdir -p $@
$(out)/xdg-%.h: $(xml) | $(out)
	wayland-scanner $*-header $< $@
$(out)/xdg.c: $(xml) | $(out)
	wayland-scanner private-code $< $@
