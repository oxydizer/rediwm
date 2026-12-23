# Independent of the desktop build graph and its dependency discovery.
.DEFAULT_GOAL := all
renderer ?= pixman
ZIG_FLAGS ?=
out := ../../zig-out/native-scene
ifneq ($(renderer),pixman)
out := ../../zig-out/native-$(renderer)
endif
protocols := $(shell pkg-config --variable=pkgdatadir wayland-protocols)
stable := $(protocols)/stable
xdg := $(stable)/xdg-shell/xdg-shell.xml
viewporter := $(stable)/viewporter/viewporter.xml
libs := wayland-server pixman-1
server := $(out)/rediwm-native-headless
native_objects := $(addprefix $(out)/,server.o output.o damage.o scale.o color.o color_pixels.o layer.o window.o dialog.o popup.o desktop.o capture.o lock.o security.o foreign.o tree.o)
protocol_objects := $(addprefix $(out)/,xdg.o fractional-scale.o xdg-output.o color-management.o layer-shell.o xdg-dialog.o capture-source.o capture-copy.o session-lock.o security-context.o ext-foreign-list.o presentation-protocol.o fifo.o commit-timing.o viewporter.o single-pixel-buffer.o alpha-modifier.o)
ifeq ($(xwayland),1)
CPPFLAGS += -DREDIWM_NATIVE_XWAYLAND
libs += xcb xcb-composite xcb-xfixes xau
native_objects += $(out)/xwm.o $(out)/xselection.o $(out)/xlaunch.o
$(out)/xlaunch.o: desktop.h
$(out)/xwm.o $(out)/xselection.o: xselection.h desktop.h clipboard.h seat.h
protocol_objects += $(out)/xwayland-shell.o
$(out)/xwm.o: $(out)/xwayland-shell-server.h desktop.h
endif
ifneq ($(renderer),pixman)
libs += libdrm gbm
native_objects += $(out)/dmabuf.o $(out)/sync.o
protocol_objects += $(out)/linux-dmabuf.o $(out)/syncobj.o
$(out)/sync.o: $(out)/syncobj-server.h
$(out)/dmabuf.o: ../platform/dmabuf_sync.h $(out)/linux-dmabuf-server.h
$(out)/kms.o $(out)/server.o $(out)/damage.o $(out)/nested.o $(out)/direct_input.o: override CPPFLAGS += -DREDIWM_NATIVE_GPU
$(out)/server.o $(out)/damage.o $(out)/nested.o $(out)/gles.o $(out)/dmabuf.o $(out)/sync.o: gles.h dmabuf.h sync.h
endif
ifeq ($(renderer),gles)
libs += egl glesv2
native_objects += $(out)/gles.o
$(out)/server.o $(out)/kms.o: override CPPFLAGS += -DREDIWM_NATIVE_GLES
$(out)/gles.o: ../scene_dma_image.h ../scene_program_build.h ../scene_pass_uniform.h $(out)/gles_sources.h $(out)/draw_uniforms.h
endif
ifeq ($(renderer),vulkan)
libs += vulkan
native_objects += $(out)/vulkan.o $(out)/vulkan_dma.o
$(out)/vulkan.o $(out)/vulkan_dma.o: ../vk/dma_layout.h vulkan_dma.h dmabuf.h ../platform/dmabuf_sync.h
$(out)/server.o: override CPPFLAGS += -DREDIWM_NATIVE_VULKAN
$(out)/server.o $(out)/vulkan.o: vulkan.h
$(out)/vulkan.o: ../vk/pipeline_build.h ../surface_transform.h ../scene_quad.h texture_mapping.h $(out)/shader_modules.h $(out)/draw_uniforms.h
endif
ifneq ($(renderer),pixman)
shader_dir ?= ../shaders
$(out)/gles_sources.h $(out)/draw_uniforms.h $(out)/shader_modules.h &: ../../tools/scene_shaders.py $(wildcard $(shader_dir)/*.glsl $(shader_dir)/*.def $(shader_dir)/spirv/*.spv) | $(out)
	python3 ../../tools/scene_shaders.py embed $(out)
endif
common := $(native_objects) $(protocol_objects) $(out)/node.o
node_headers := color.h layer.h capture.h lock.h output.h window.h popup.h ../node_core.h ../node_attachment.h ../scene_graph.h ../scene_sector.h
$(out)/node.o: ../node.c $(node_headers) Makefile | $(out)
	$(CC) $(CPPFLAGS) -std=c11 -Wall -Wextra -Werror $(CFLAGS) $(shell pkg-config --cflags wayland-server pixman-1) -c $< -o $@
.PHONY: all
all: $(server)

$(server): ../native_headless.zig ../native_visibility.zig ../native_protocols.zig ../native_pacing.zig ../native_feedback.zig ../native_pixels.zig ../native_resource.zig ../native_viewport.zig $(out)/scene.zig ../xwayland_scale.zig ../output/auto_row.zig ../layer_layout.zig ../platform/mod.zig ../resize.zig ../platform/clock.zig ../platform/wake.zig $(common) Makefile
	zig build-exe $(ZIG_FLAGS) --dep native_scene --dep platform -Mroot=../native_headless.zig -Mplatform=../platform/mod.zig -Mnative_scene=$(out)/scene.zig $(common) -lc $(shell pkg-config --libs $(libs)) -femit-bin=$@

$(out)/color_pixels.o: ../shaders/matrices.glsl
$(out)/scale.o: $(out)/fractional-scale-server.h $(out)/xdg-output-server.h
$(out)/color.o: $(out)/color-management-server.h
$(out)/layer.o: $(out)/layer-shell-server.h
$(out)/capture.o: $(out)/capture-source-server.h $(out)/capture-copy-server.h desktop.h
$(out)/lock.o: $(out)/session-lock-server.h desktop.h
$(out)/security.o: $(out)/security-context-server.h desktop.h
$(out)/foreign.o: $(out)/ext-foreign-list-server.h
scene_headers := $(out)/fifo-server.h $(out)/commit-timing-server.h
scene_headers += $(out)/presentation-protocol-server.h
scene_headers += $(out)/viewporter-server.h $(out)/single-pixel-buffer-server.h $(out)/alpha-modifier-server.h
$(out)/dialog.o: $(out)/xdg-dialog-server.h
$(out)/server.o $(out)/window.o $(out)/popup.o $(out)/dialog.o: $(out)/xdg-server.h
$(out)/nested.o $(out)/seat.o $(out)/desktop.o $(out)/server.o: desktop.h
$(out)/gles.o: ../surface_transform.h ../scene_quad.h texture_mapping.h
$(native_objects): $(out)/%.o: %.c server.h $(node_headers) ../surface_layout.h Makefile
	$(CC) $(CPPFLAGS) -std=c11 -Wall -Wextra -Werror -Wno-unused-parameter $(CFLAGS) -I.. -I$(out) $(shell pkg-config --cflags $(libs)) -c $< -o $@

idle_objects := $(out)/ext-idle-notify.o $(out)/idle-inhibit.o
pointer_protocols := pointer-constraints relative-pointer pointer-warp
pointer_objects := $(addprefix $(out)/,$(addsuffix .o,$(pointer_protocols)))
$(protocol_objects) $(pointer_objects) $(idle_objects) $(out)/primary-selection.o $(out)/cursor-shape.o $(out)/tablet.o $(out)/xdg-activation.o $(out)/text-input.o: $(out)/%.o: $(out)/%.c
	$(CC) $(CFLAGS) $(shell pkg-config --cflags wayland-server) -c $< -o $@

$(out):
	mkdir -p $@

define protocol
$(out)/$(1)-%.h: $(2) | $(out)
	wayland-scanner $$*-header $$< $$@
$(out)/$(1).c: $(2) | $(out)
	wayland-scanner private-code $$< $$@
endef
$(eval $(call protocol,syncobj,$(protocols)/staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml))
$(eval $(call protocol,linux-dmabuf,$(stable)/linux-dmabuf/linux-dmabuf-v1.xml))
$(eval $(call protocol,xdg,$(xdg)))
$(eval $(call protocol,fractional-scale,$(protocols)/staging/fractional-scale/fractional-scale-v1.xml))
$(eval $(call protocol,xdg-output,$(protocols)/unstable/xdg-output/xdg-output-unstable-v1.xml))
$(eval $(call protocol,color-management,$(protocols)/staging/color-management/color-management-v1.xml))
$(eval $(call protocol,layer-shell,../../protocol/wlr-layer-shell-unstable-v1.xml))
$(eval $(call protocol,ext-idle-notify,$(protocols)/staging/ext-idle-notify/ext-idle-notify-v1.xml))
$(eval $(call protocol,idle-inhibit,$(protocols)/unstable/idle-inhibit/idle-inhibit-unstable-v1.xml))
$(eval $(call protocol,primary-selection,$(protocols)/unstable/primary-selection/primary-selection-unstable-v1.xml))
$(eval $(call protocol,pointer-constraints,$(protocols)/unstable/pointer-constraints/pointer-constraints-unstable-v1.xml))
$(eval $(call protocol,relative-pointer,$(protocols)/unstable/relative-pointer/relative-pointer-unstable-v1.xml))
$(eval $(call protocol,pointer-warp,$(protocols)/staging/pointer-warp/pointer-warp-v1.xml))
$(eval $(call protocol,text-input,$(protocols)/unstable/text-input/text-input-unstable-v3.xml))
$(eval $(call protocol,xdg-activation,$(protocols)/staging/xdg-activation/xdg-activation-v1.xml))
$(eval $(call protocol,capture-source,$(protocols)/staging/ext-image-capture-source/ext-image-capture-source-v1.xml))
$(eval $(call protocol,capture-copy,$(protocols)/staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml))
$(eval $(call protocol,session-lock,$(protocols)/staging/ext-session-lock/ext-session-lock-v1.xml))
$(eval $(call protocol,xwayland-shell,$(protocols)/staging/xwayland-shell/xwayland-shell-v1.xml))
$(eval $(call protocol,security-context,$(protocols)/staging/security-context/security-context-v1.xml))
$(eval $(call protocol,ext-foreign-list,$(protocols)/staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml))
$(eval $(call protocol,xdg-dialog,$(protocols)/staging/xdg-dialog/xdg-dialog-v1.xml))
$(eval $(call protocol,cursor-shape,$(protocols)/staging/cursor-shape/cursor-shape-v1.xml))
$(eval $(call protocol,tablet,$(stable)/tablet/tablet-v2.xml))
$(eval $(call protocol,presentation-protocol,$(stable)/presentation-time/presentation-time.xml))
$(eval $(call protocol,fifo,$(protocols)/staging/fifo/fifo-v1.xml))
$(eval $(call protocol,commit-timing,$(protocols)/staging/commit-timing/commit-timing-v1.xml))
$(eval $(call protocol,viewporter,$(viewporter)))
$(eval $(call protocol,single-pixel-buffer,$(protocols)/staging/single-pixel-buffer/single-pixel-buffer-v1.xml))
$(eval $(call protocol,alpha-modifier,$(protocols)/staging/alpha-modifier/alpha-modifier-v1.xml))

.PHONY: gles
gles:
	$(MAKE) renderer=gles all nested

nested_sources := $(out)/nested.o $(out)/seat.o $(out)/idle.o $(out)/pointer.o $(out)/clipboard.o $(out)/drag.o $(out)/cursor.o $(out)/touch.o $(out)/activation.o $(out)/text_input.o
$(out)/activation.o: $(out)/xdg-activation-server.h
$(out)/text_input.o: $(out)/text-input-server.h $(out)/text-input-client.h
$(out)/pointer.o: seat_internal.h $(foreach name,$(pointer_protocols),$(out)/$(name)-client.h $(out)/$(name)-server.h)
ifneq ($(renderer),pixman)
nested_sources += $(out)/nested_dma.o
$(out)/nested_dma.o $(out)/nested.o: nested_dma.h gles.h dmabuf.h $(out)/linux-dmabuf-client.h
endif
nested_objects := $(nested_sources) $(pointer_objects) $(idle_objects) $(out)/primary-selection.o $(out)/text-input.o $(out)/xdg-activation.o $(out)/cursor-shape.o $(out)/tablet.o
$(out)/clipboard.o $(out)/drag.o $(out)/seat.o: drag.h
$(out)/clipboard.o: $(out)/primary-selection-server.h
$(out)/cursor.o: $(out)/cursor-shape-server.h $(out)/cursor-shape-client.h
.PHONY: nested
nested: $(out)/rediwm-native-nested

$(out)/rediwm-native-nested: ../native_scroll.zig ../native_serial.zig $(out)/seat.zig ../native_nested.zig ../platform/login_io.zig ../native_headless.zig ../native_visibility.zig ../native_protocols.zig ../native_pacing.zig ../native_feedback.zig ../native_pixels.zig ../native_resource.zig ../native_viewport.zig $(out)/scene.zig ../xwayland_scale.zig ../output/auto_row.zig ../layer_layout.zig ../platform/mod.zig ../resize.zig ../platform/clock.zig ../platform/wake.zig $(nested_objects) $(common) Makefile
	zig build-exe $(ZIG_FLAGS) --dep native_seat --dep native_scene --dep platform -Mroot=../native_nested.zig -Mplatform=../platform/mod.zig -Mnative_scene=$(out)/scene.zig -Mnative_seat=$(out)/seat.zig $(nested_objects) $(common) -lc $(shell pkg-config --libs $(libs) wayland-client) -femit-bin=$@

$(out)/nested.o $(out)/seat.o: $(out)/xdg-client.h
$(out)/seat.o: seat_internal.h
$(out)/idle.o: $(out)/ext-idle-notify-server.h $(out)/idle-inhibit-server.h
$(out)/nested.o: $(out)/presentation-protocol-client.h $(out)/fractional-scale-client.h $(out)/viewporter-client.h
$(nested_sources): $(out)/%.o: %.c server.h $(node_headers) ../surface_layout.h seat.h pointer.h text_input.h activation.h clipboard.h cursor.h touch.h Makefile
	$(CC) $(CPPFLAGS) -std=c11 -Wall -Wextra -Werror -Wno-unused-parameter $(CFLAGS) -I$(out) $(shell pkg-config --cflags $(libs) wayland-client) -c $< -o $@

ifeq ($(kms),1)
kms_objects := $(out)/kms.o $(out)/kms_connectors.o $(out)/direct_input.o $(out)/direct_pointer.o $(out)/direct_touch.o
ifneq ($(renderer),pixman)
kms_objects += $(out)/kms_gpu.o $(out)/kms_hdr.o
$(out)/kms_hdr.o $(out)/kms.o: kms_hdr.h
$(out)/kms_gpu.o $(out)/kms.o: kms_gpu.h dmabuf.h
endif
$(kms_objects): $(out)/%.o: %.c kms_connectors.h direct_input.h direct_pointer.h direct_motion.h direct_touch.h server.h $(node_headers) ../surface_layout.h seat.h pointer.h text_input.h activation.h clipboard.h cursor.h touch.h desktop.h $(out)/presentation-protocol-server.h Makefile
	$(CC) $(CPPFLAGS) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -I$(out) $(shell pkg-config --cflags $(libs) libdrm libseat libinput libudev xkbcommon wayland-client) -c $< -o $@
endif

.PHONY: archive
archive: $(scene_headers) $(out)/librediwm-native.a
$(out)/librediwm-native.a: $(nested_objects) $(common) $(kms_objects)
	$(AR) rcs $@ $^

.DELETE_ON_ERROR:
$(out)/scene.zig: protocols.h ../surface_transform.h $(scene_headers) server.h $(node_headers) ../surface_layout.h Makefile | $(out)
	zig translate-c -lc $(shell pkg-config --cflags wayland-server pixman-1) -I$(out) protocols.h > $@

.PHONY: visibility-test-object
visibility-test-object: $(out)/scene.zig
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene -Mroot=../native_visibility.zig -Mnative_scene=$< -femit-bin=$(out)/visibility-test.o

$(out)/seat.zig: $(wildcard *.h) $(node_headers) ../surface_layout.h Makefile | $(out)
	zig translate-c -lc $(shell pkg-config --cflags wayland-server wayland-client pixman-1) seat_internal.h > $@

.PHONY: test-serial test-scroll
test-serial test-scroll: test-%: $(out)/seat.zig
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_seat -Mroot=../native_$*.zig -Mnative_seat=$< -femit-bin=$(out)/$*-test.o
	$(CC) -UNDEBUG -I. ../../tests/native_scene/$*.c $(out)/$*-test.o $(shell pkg-config --cflags --libs wayland-client wayland-server pixman-1) -o $(out)/$*-test
	$(out)/$*-test

.PHONY: test-protocols
test-protocols: $(out)/scene.zig $(out)/presentation-protocol.o $(out)/fifo.o $(out)/commit-timing.o $(out)/viewporter.o $(out)/single-pixel-buffer.o $(out)/alpha-modifier.o
	zig build-obj $(ZIG_FLAGS) -lc --dep native_scene -Mroot=../native_protocols.zig -Mnative_scene=$< -femit-bin=$(out)/protocols-test.o
	zig test $(ZIG_FLAGS) -lc --dep native_scene -Mroot=../../tests/native_scene/protocols.zig -Mnative_scene=$< $(out)/protocols-test.o $(filter %.o,$^) $(shell pkg-config --libs wayland-server pixman-1)
