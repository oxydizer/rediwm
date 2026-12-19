# Independent of the desktop build graph and its dependency discovery.
out := ../../zig-out/native-scene
stable := $(shell pkg-config --variable=pkgdatadir wayland-protocols)/stable
xdg := $(stable)/xdg-shell/xdg-shell.xml
viewporter := $(stable)/viewporter/viewporter.xml
libs := wayland-server pixman-1
server := $(out)/rediwm-native-headless
common := $(out)/server.o $(out)/tree.o $(out)/viewport.o $(out)/xdg.o $(out)/viewporter.o
.PHONY: all
all: $(server)

$(server): ../native_headless.zig ../platform/clock.zig $(common) Makefile
	zig build-exe ../native_headless.zig $(common) -lc $(shell pkg-config --libs $(libs)) -femit-bin=$@

$(out)/server.o: $(out)/xdg-server.h
$(out)/viewport.o: ../surface_transform.h $(out)/viewporter-server.h
$(out)/server.o $(out)/tree.o $(out)/viewport.o: $(out)/%.o: %.c server.h ../surface_layout.h Makefile
	$(CC) -std=c11 -Wall -Wextra -Werror -Wno-unused-parameter $(CFLAGS) -I.. -I$(out) $(shell pkg-config --cflags $(libs)) -c $< -o $@

$(out)/xdg.o $(out)/viewporter.o: $(out)/%.o: $(out)/%.c
	$(CC) $(CFLAGS) $(shell pkg-config --cflags wayland-server) -c $< -o $@

$(out):
	mkdir -p $@
$(out)/xdg-%.h: $(xdg) | $(out)
	wayland-scanner $*-header $< $@
$(out)/xdg.c: $(xdg) | $(out)
	wayland-scanner private-code $< $@

$(out)/viewporter-%.h: $(viewporter) | $(out)
	wayland-scanner $*-header $< $@
$(out)/viewporter.c: $(viewporter) | $(out)
	wayland-scanner private-code $< $@

.PHONY: nested
nested: $(out)/rediwm-native-nested

$(out)/rediwm-native-nested: ../native_nested.zig ../native_headless.zig ../platform/clock.zig $(out)/nested.o $(out)/seat.o $(common) Makefile
	zig build-exe ../native_nested.zig $(out)/nested.o $(out)/seat.o $(common) -lc $(shell pkg-config --libs $(libs) wayland-client) -femit-bin=$@

$(out)/nested.o: $(out)/xdg-client.h
$(out)/nested.o $(out)/seat.o: $(out)/%.o: %.c server.h ../surface_layout.h seat.h Makefile
	$(CC) -std=c11 -Wall -Wextra -Werror -Wno-unused-parameter $(CFLAGS) -I$(out) $(shell pkg-config --cflags $(libs) wayland-client) -c $< -o $@
