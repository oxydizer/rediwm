out := ../../zig-out/native-scene

# The replay objects use the renderer-independent Pixman bindings. The
# DMA-BUF fixture generates its own GPU bindings and replaces the DRM calls.
# Keep this lane separate from the real GLES/Vulkan smoke executables.
.PHONY: replay-fixtures
replay-fixtures:
	$(MAKE) -C ../../src/native renderer=pixman out=../../zig-out/native-scene test-protocols
	$(MAKE) -C ../../src/native renderer=pixman out=../../zig-out/native-scene test-transactions
	$(MAKE) -C ../../src/native renderer=pixman out=../../zig-out/native-scene test-seat
	$(MAKE) -C ../../src/native renderer=pixman out=../../zig-out/native-scene test-pointer
	zig test $(ZIG_FLAGS) -lc ../../src/native_relative_trace.zig
	$(MAKE) -C ../../src/native renderer=pixman out=../../zig-out/native-scene test-dmabuf
	$(MAKE) -C ../../src/native renderer=pixman out=../../zig-out/native-scene test-capture
	$(MAKE) -C ../../src/native renderer=pixman out=../../zig-out/native-scene test-shell

.PHONY: smoke
smoke: replay-fixtures
	$(MAKE) -C ../../src/native all $(out)/fractional-scale-client.h $(out)/xdg-output-client.h $(out)/xdg-client.h $(out)/viewporter-client.h $(out)/ext-foreign-list-client.h $(out)/cursor-shape-client.h $(out)/cursor-shape.c $(out)/tablet.c $(out)/pointer-gestures-client.h $(out)/pointer-gestures.c
	$(CC) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -UNDEBUG -Wno-unused-parameter -I$(out) client.c input.c tree.c $(out)/fractional-scale.c $(out)/xdg-output.c $(out)/xdg.c $(out)/viewporter.c $(out)/cursor-shape.c $(out)/tablet.c $(out)/pointer-gestures.c \
		$(shell pkg-config --cflags --libs wayland-client) -o $(out)/client
	$(MAKE) frames
	python3 smoke.py $(out)

.PHONY: frames
frames:
	$(MAKE) -C ../../src/native frame-test-object $(out)/node.o
	$(CC) $(FRAME_FLAGS) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -UNDEBUG -I../../src/native damage.c $(out)/frame-test.o $(out)/node.o \
		$(shell pkg-config --cflags --libs pixman-1 wayland-server) -lm -o $(out)/damage-test
	$(out)/damage-test
	$(CC) $(FRAME_FLAGS) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -UNDEBUG -I../../src/native scale.c $(out)/frame-test.o $(out)/node.o \
		$(shell pkg-config --cflags --libs pixman-1 wayland-server) -lm -o $(out)/scale-test
	$(out)/scale-test

# Simulate imported storage metadata without a graphics device.
gpu_flags := -DREDIWM_NATIVE_GPU=1 $(shell pkg-config --cflags libdrm gbm)
.PHONY: gpu-frame-guard
gpu-frame-guard:
	$(MAKE) frames out=$(out)/gpu-frame-guard scene_flags="$(gpu_flags)" FRAME_FLAGS="$(gpu_flags)"

# GLES-owned predecessor metadata and actual exact damage comparison.
.PHONY: gles-frame-guard
gles-frame-guard:
	$(MAKE) frames renderer=gles out=$(out)/gles-frame-guard FRAME_FLAGS="$(gpu_flags) -DREDIWM_NATIVE_GLES=1"


# The three direct-input fixtures share one translated binding. Prepare
# it once before their parallel recursive object builds can consume it.
.PHONY: direct-bindings
direct-bindings:
	$(MAKE) -C ../../src/native $(out)/direct.zig

# No device, compositor, or private seat is required.
.PHONY: input-preferences
input-preferences: direct-bindings
	$(MAKE) -C ../../src/native $(out)/direct-pointer-test.o
	$(CC) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -UNDEBUG -I../../src/native \
		$(shell pkg-config --atleast-version=1.33.0 libinput && echo -DREDIWM_LIBINPUT_133) \
		input_preferences.c $(out)/direct-pointer-test.o \
		$(shell pkg-config --cflags libinput wayland-server) $(shell pkg-config --libs wayland-server) -o $(out)/input-preferences-test
	$(out)/input-preferences-test

.PHONY: motion-precision
motion-precision: direct-bindings
	$(MAKE) -C ../../src/native $(out)/direct-motion-test.o
	$(CC) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -UNDEBUG -I../../src/native \
		motion_precision.c $(out)/direct-motion-test.o $(shell pkg-config --cflags wayland-server) -lm -o $(out)/motion-precision-test
	$(out)/motion-precision-test

.PHONY: touch-mapping
touch-mapping: direct-bindings
	$(MAKE) -C ../../src/native $(out)/direct-touch-test.o
	$(CC) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -UNDEBUG -I../../src/native \
		touch_mapping.c $(out)/direct-touch-test.o \
		$(shell pkg-config --cflags libinput pixman-1 wayland-server) $(shell pkg-config --libs wayland-server) -lm -o $(out)/touch-mapping-test
	$(out)/touch-mapping-test

.PHONY: nested
nested: smoke
	$(MAKE) -C ../../src/native test-serial test-scroll
	$(MAKE) -C ../../src/native nested
	python3 smoke.py $(out) --nested

.PHONY: outer
outer: nested
	python3 outer.py $(out)
	python3 outer.py $(out) --density

.PHONY: isolated
isolated: nested
	python3 outer.py $(out) --isolated

.PHONY: interop
interop: nested
	python3 outer.py $(out) --interop

# Keep the GLES builds out of the Pixman output directory. Check diagnostics
# so an automatic software fallback cannot pass the renderer comparison.
.PHONY: gles
gles:
	@set -eu; log=$$(mktemp); trap 'rm -f "$$log"' EXIT; \
	if ! $(MAKE) renderer=gles out=../../zig-out/native-gles interop >"$$log" 2>&1; then \
		tail -60 "$$log"; exit 1; \
	fi; \
	grep -E 'native GLES|passed:' "$$log"; \
	grep -q '^native GLES renderer:' "$$log" && ! grep -q 'using Pixman' "$$log"

.PHONY: readback
readback:
	@set -e; for api in gles vulkan; do \
		dir=../../zig-out/native-$$api; \
		$(MAKE) renderer=$$api out=$$dir smoke; \
		python3 smoke.py $$dir --readback $$api; \
		if [ "$$api" = gles ]; then python3 smoke.py $$dir --readback gles --reject-bgra; fi; \
		python3 smoke.py $$dir --readback $$api --fail-readback; \
	done

.PHONY: gles-fallback
gles-fallback: gles
	@set -eu; log=$$(mktemp); trap 'rm -f "$$log"' EXIT; \
	if ! python3 outer.py ../../zig-out/native-gles --isolated --interop >"$$log" 2>&1; then \
		tail -60 "$$log"; exit 1; \
	fi; \
	grep -E 'native GLES|passed:' "$$log"; \
	grep -q '^native GLES unavailable .*using Pixman' "$$log"

.PHONY: dmabuf
dmabuf: gles
	python3 outer.py ../../zig-out/native-gles --dmabuf

.PHONY: timelines
timelines: gles
	python3 outer.py ../../zig-out/native-gles --interop --dmabuf --timelines

.PHONY: desktop
desktop: nested
	cd ../.. && zig build -Dnative-desktop=pixman --prefix zig-out/native-desktop-pixman
	python3 smoke.py $(out) --nested --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop
	@for case in tilde name unset default invalid corrupt theme override; do \
		python3 smoke.py $(out) --nested --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --wallpaper-case "$case" || exit $?; \
	done
	cd ../.. && zig build -Dnative-desktop=gles --prefix zig-out/native-desktop-gles
	python3 smoke.py $(out) --nested --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop

.PHONY: native-emoji
native-emoji: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --emoji-picker

.PHONY: native-volume
native-volume: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --volume

.PHONY: native-media-popup
native-media-popup: desktop
	cd ../.. && zig build -Dnative-desktop=pixman --prefix zig-out/native-media-fixture build-media-fixture
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --media-fixture ../../zig-out/native-media-fixture/bin/media-bus-test

.PHONY: native-calendar
native-calendar: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --calendar

.PHONY: native-power-menu
native-power-menu: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --power-menu

.PHONY: native-notifications
native-notifications: desktop
	dbus-run-session -- env REDIWM_NATIVE_NOTIFICATION_TEST_PRIVATE=1 python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --notifications

.PHONY: desktop-input
desktop-input: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --density
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop --density
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --interop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop --interop --dmabuf --timelines

.PHONY: pacing
pacing: desktop
	python3 outer.py $(out) --pacing
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --pacing
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop --pacing

# Require a working Vulkan ICD and a real render node. No physical KMS device is opened.
.PHONY: vulkan-dma
vulkan-dma: vulkan-build
	python3 outer.py ../../zig-out/native-vulkan --desktop ../../zig-out/native-desktop-vulkan/bin/rediwm-native-desktop --vk-driver "$(driver)" --render-node "$(render)" --dmabuf --timelines
	python3 kms.py --gpu "$(render)" ../../zig-out/native-kms-vulkan/bin/rediwm-native-desktop

# Render into real GBM targets on a render node. KMS itself is a private fixture.
.PHONY: gpu-output
gpu-output: smoke
	cd ../.. && zig build -Dnative-desktop=gles -Dnative-kms=true --prefix zig-out/native-kms-gles
	cd ../.. && zig build -Dnative-desktop=vulkan -Dnative-kms=true --prefix zig-out/native-kms-vulkan
	python3 kms.py --gpu "$(render)" ../../zig-out/native-kms-gles/bin/rediwm-native-desktop \
		../../zig-out/native-kms-vulkan/bin/rediwm-native-desktop

.PHONY: vulkan-fifo
vulkan-fifo: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop --pacing --vkcube --render-node "$(render)" --vk-driver "$(driver)"

.PHONY: render-node
render-node: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop --render-node "$(render)" --dmabuf --timelines
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop --render-node missing --density

.PHONY: touch
touch: desktop
	env -i PATH="$$PATH" python3 touch.py $(out)/rediwm-native-nested \
		../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop \
		../../zig-out/native-desktop-gles/bin/rediwm-native-desktop

.PHONY: clean-build
clean-build:
	python3 clean_build.py

.PHONY: toolkits
toolkits: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --toolkits
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop --toolkits

.PHONY: kms
kms: smoke
	$(MAKE) -C ../../src/native test-kms
	cd ../.. && zig build -Dnative-desktop=pixman -Dnative-kms=true --prefix zig-out/native-kms-pixman
	cd ../.. && zig build -Dnative-desktop=gles -Dnative-kms=true --prefix zig-out/native-kms-gles
	python3 kms.py $(if $(editor),--editor $(editor)) ../../zig-out/native-kms-pixman/bin/rediwm-native-desktop \
		../../zig-out/native-kms-gles/bin/rediwm-native-desktop

.PHONY: security
security: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --security
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop --security --contrast

.PHONY: xwayland-build xwayland
xwayland-build:
	cd ../.. && zig build -Dnative-desktop=pixman -Dnative-xwayland=true -Dnative-session=true --prefix zig-out/native-x11-pixman
	cd ../.. && zig build -Dnative-desktop=gles -Dnative-xwayland=true -Dnative-session=true --prefix zig-out/native-x11-gles

xwayland: nested xwayland-build
	python3 outer.py $(out) --desktop ../../zig-out/native-x11-pixman/bin/rediwm-native-desktop --xwayland
	python3 outer.py $(out) --desktop ../../zig-out/native-x11-gles/bin/rediwm-native-desktop --xwayland
	@set -eu; for renderer in pixman gles; do \
		for scale in auto 1.5; do \
			python3 outer.py $(out) --desktop ../../zig-out/native-x11-$$renderer/bin/rediwm-native-desktop --xwayland --x11-scale $$scale; \
		done; \
	done

	python3 outer.py $(out) --desktop ../../zig-out/native-x11-pixman/bin/rediwm-native-desktop --owned-xwayland
	python3 outer.py $(out) --desktop ../../zig-out/native-x11-gles/bin/rediwm-native-desktop --owned-xwayland --supervised

.PHONY: glx
glx: nested xwayland-build
	python3 outer.py $(out) --desktop ../../zig-out/native-x11-gles/bin/rediwm-native-desktop --owned-xwayland --glx-render "$(render)" $(if $(peer),--glx-peer "$(peer)")
	python3 outer.py $(out) --desktop ../../zig-out/native-x11-gles/bin/rediwm-native-desktop --owned-xwayland --glx-render "$(render)" $(if $(peer),--glx-peer "$(peer)") --supervised

.PHONY: apps-build apps
apps-build:
	cd ../.. && zig build -Dnative-desktop=pixman -Dnative-apps=true -Dinstall-prefix="$$PWD/zig-out/native-suite" --prefix zig-out/native-suite

apps: nested apps-build
	python3 smoke.py $(out) --nested --desktop ../../zig-out/native-suite/bin/rediwm-native-desktop --bundled
	python3 outer.py $(out) --desktop ../../zig-out/native-suite/bin/rediwm-native-desktop --bundled --build-run --interop

.PHONY: auth auth-build
auth-build:
	cd ../.. && zig build -Dnative-desktop=pixman -Dnative-auth=true -Dnative-session=true --prefix zig-out/native-auth-pixman
	cd ../.. && zig build -Dnative-desktop=gles -Dnative-auth=true -Dnative-session=true --prefix zig-out/native-auth-gles

auth: nested auth-build
	cd ../.. && zig build -Dnative-desktop=pixman -Dnative-auth=true test-native-auth
	cd ../.. && zig build -Dnative-desktop=gles -Dnative-auth=true test-native-auth

.PHONY: supervised
supervised: nested auth-build
	python3 outer.py $(out) --desktop ../../zig-out/native-auth-pixman/bin/rediwm-native-desktop --supervised
	python3 outer.py $(out) --desktop ../../zig-out/native-auth-gles/bin/rediwm-native-desktop --supervised

.PHONY: vulkan-build vulkan
vulkan-build:
	$(MAKE) renderer=vulkan out=../../zig-out/native-vulkan nested
	cd ../.. && zig build -Dnative-desktop=vulkan --prefix zig-out/native-desktop-vulkan
	cd ../.. && zig build -Dnative-desktop=vulkan -Dnative-kms=true --prefix zig-out/native-kms-vulkan

vulkan: nested vulkan-build
	python3 vulkan.py ../../zig-out/native-vulkan $(if $(driver),--vk-driver $(driver))

.PHONY: color
color: desktop vulkan-build
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --color
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop --color
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-vulkan/bin/rediwm-native-desktop --color

.PHONY: idle
idle: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --idle
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-gles/bin/rediwm-native-desktop --idle

.PHONY: power
power:
	cd ../.. && zig build -Dnative-desktop=pixman -Dnative-auth=true -Dnative-kms=true --prefix zig-out/native-power-pixman
	cd ../.. && zig build -Dnative-desktop=gles -Dnative-auth=true -Dnative-kms=true --prefix zig-out/native-power-gles
	python3 kms.py --power ../../zig-out/native-power-pixman/bin/rediwm-native-desktop \
		../../zig-out/native-power-gles/bin/rediwm-native-desktop

.PHONY: native-screenshot-output
native-screenshot-output: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --native-screenshot-output
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --native-screenshot-clipboard-only

.PHONY: native-screenshot-picker
native-screenshot-picker: desktop
	python3 outer.py $(out) --desktop ../../zig-out/native-desktop-pixman/bin/rediwm-native-desktop --native-screenshot-picker

.PHONY: native-capture-receipt
native-capture-receipt: desktop apps-build
	python3 outer.py $(out) --desktop ../../zig-out/native-suite/bin/rediwm-native-desktop --bundled --native-screenshot-output --native-capture-receipt

.PHONY: native-recording
native-recording: desktop apps-build
	python3 outer.py $(out) --desktop ../../zig-out/native-suite/bin/rediwm-native-desktop --bundled --native-recording

# Standalone native xdg client for a bounded, connection-private physical resize.
resize_xdg := $(shell pkg-config --variable=pkgdatadir wayland-protocols)/stable/xdg-shell/xdg-shell.xml
resize_presentation := $(shell pkg-config --variable=pkgdatadir wayland-protocols)/stable/presentation-time/presentation-time.xml
resize_layer := ../../protocol/wlr-layer-shell-unstable-v1.xml
.PHONY: resize-fixture
resize-fixture:
	mkdir -p $(out)
	wayland-scanner client-header $(resize_xdg) $(out)/resize-xdg-client.h
	wayland-scanner private-code $(resize_xdg) $(out)/resize-xdg.c
	wayland-scanner client-header $(resize_layer) $(out)/resize-layer-client.h
	wayland-scanner private-code $(resize_layer) $(out)/resize-layer.c
	wayland-scanner client-header $(resize_presentation) $(out)/resize-presentation-client.h
	wayland-scanner private-code $(resize_presentation) $(out)/resize-presentation.c
	$(CC) -O2 -std=c11 -Wall -Wextra -Werror $(CFLAGS) -UNDEBUG -I$(out) resize_fixture.c resize_background.c $(out)/resize-xdg.c $(out)/resize-layer.c $(out)/resize-presentation.c $(shell pkg-config --cflags --libs wayland-client) -o $(out)/resize-fixture
	git rev-parse HEAD > $(out)/resize-fixture.head
