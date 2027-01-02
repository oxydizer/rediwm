# Independent of the desktop build graph and its dependency discovery.
.DEFAULT_GOAL := all
renderer ?= pixman
ZIG_FLAGS ?=
# Standalone native roots share the real UI module just like the installed
# desktop. Only the pure painter paths are used; no UI toolkit discovery.
band_ui_dep := --dep ui
band_ui_modules := --dep border_glow -Mui=../ui/mod.zig -Mborder_glow=../border_glow.zig
band_ui_sources := ../native_band.zig ../start_menu/preview_band_policy.zig ../native_pair_presentation.zig ../ui/mod.zig ../ui/control_band_ink.zig ../ui/control_band_raster.zig ../ui/blend.zig ../ui/window_chrome.zig ../ui/window_shape.zig ../ui/sdf.zig ../border_glow.zig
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
protocol_objects := $(addprefix $(out)/,xdg.o fractional-scale.o xdg-output.o color-management.o layer-shell.o server-decoration.o xdg-decoration.o system-bell.o xdg-dialog.o titlebar-tabs.o xdg-foreign-v1.o xdg-foreign-v2.o capture-source.o capture-copy.o session-lock.o security-context.o ext-foreign-list.o wlr-foreign.o ext-workspace.o presentation-protocol.o fifo.o commit-timing.o viewporter.o single-pixel-buffer.o alpha-modifier.o tearing-control.o content-type.o)
ifeq ($(xwayland),1)
scene_flags += -DREDIWM_NATIVE_XWAYLAND=1
libs += xcb xcb-composite xcb-xfixes
protocol_objects += $(out)/xwayland-shell.o
endif
ifneq ($(renderer),pixman)
libs += libdrm gbm
scene_flags += -DREDIWM_NATIVE_GPU=1
protocol_objects += $(out)/linux-dmabuf.o $(out)/syncobj.o
endif
ifeq ($(renderer),gles)
libs += egl glesv2
scene_flags += -DREDIWM_NATIVE_GLES=1
endif
ifeq ($(renderer),vulkan)
libs += vulkan
scene_flags += -DREDIWM_NATIVE_VULKAN=1
endif
shader_dir ?= ../shaders
$(out)/gles_sources.h $(out)/draw_uniforms.h $(out)/shader_modules.h &: ../../tools/scene_shaders.py $(wildcard $(shader_dir)/*.glsl $(shader_dir)/*.def $(shader_dir)/spirv/*.spv) | $(out)
	python3 ../../tools/scene_shaders.py embed $(out)
ifneq (,$(findstring REDIWM_NATIVE_GPU,$(scene_flags)))
gpu_headers := $(out)/linux-dmabuf-server.h $(out)/syncobj-server.h sync.h
endif
ifeq ($(renderer),gles)
gpu_headers += ../scene_dma_image.h ../scene_program_build.h gles_card_target.h gles_card.h ../scene_card_projection.h ../scene_card_uniforms.h ../scene_pass_uniform.h ../scene_quad.h $(out)/gles_sources.h $(out)/draw_uniforms.h
endif
ifeq ($(renderer),vulkan)
gpu_headers += ../vk/dma_layout.h ../vk/pipeline_build.h ../scene_quad.h $(out)/shader_modules.h $(out)/draw_uniforms.h
endif
common := $(protocol_objects) $(out)/node.o
node_headers := color.h layer.h capture.h lock.h output.h window.h popup.h ../node_core.h ../node_attachment.h ../scene_graph.h ../scene_sector.h ../scene_sector_device.h
$(out)/node.o: ../node.c $(node_headers) Makefile | $(out)
	$(CC) $(CPPFLAGS) -std=c11 -Wall -Wextra -Werror $(CFLAGS) $(shell pkg-config --cflags wayland-server pixman-1) -c $< -o $@
.PHONY: all
all: $(server)

# Every standalone Zig root uses the same named desktop_model module;
# do not import its source files relatively from native roots.
scene_sources := ../native_shadow.zig ../window_appearance.zig ../native_grade.zig ../native_inactive.zig ../native_texture_mapping.zig ../native_client_sampling.zig ../move_seam.zig ../native_move_seam.zig ../native_model_geometry.zig $(wildcard ../desktop_model/*.zig) $(band_ui_sources) ../switcher/linear_layout.zig ../switcher/layout.zig ../switcher/hub.zig ../switcher/app_identity.zig ../native_circle.zig ../native_circle_clip.zig ../switcher/cover_flow_layout.zig ../scene_card_projection.h ../snap_model.zig ../native_auto_layout.zig ../native_strip.zig ../native_seam.zig ../scroll_resize_seam.zig ../native_strip_motion.zig ../native_strip_gesture.zig ../scroll_layout.zig ../scroll_layout_geometry.zig ../scroll_quarter_restore.zig ../native_chip_order.zig ../taskbar/window_list.zig ../scroll_targets.zig ../session/settings_ids.zig ../tiling_membership.zig ../native_placement.zig ../window_command_model.zig ../window_swap_model.zig ../window_strip_command.zig ../auto_layout.zig ../native_workspace.zig ../native_server.zig ../native_relative_trace.zig ../native_border_input_trace.zig ../native_state_note.zig ../native_snap_preview.zig ../native_surface.zig ../native_opaque.zig ../native_render.zig ../native_render_views.zig ../native_backdrop.zig ../native_frame_clip.zig ../native_pair_presentation.zig ../native_callbacks.zig ../native_shell.zig ../native_preview.zig ../native_show_desktop.zig ../switcher/preview_geometry.zig ../native_surface_role.zig ../native_shell_raster.zig ../shell_surface_geometry.zig ../native_shell_windows.zig ../native_capture.zig ../native_capture_session.zig ../native_screenshot.zig ../native_core.zig ../native_tree.zig ../native_map_focus.zig ../native_pending_focus.zig ../native_game.zig ../window_map_focus.zig ../native_transaction.zig ../native_subsurface.zig ../native_color.zig ../native_output_layout.zig ../native_output_membership.zig ../native_output_geometry.zig ../native_window.zig ../native_window_rules.zig ../native_popup.zig ../native_layer.zig ../native_security.zig ../native_lock.zig ../native_conversion.zig ../shaders/matrices.glsl ../native_damage.zig ../native_damage_rect.zig ../native_frame.zig ../native_decoration.zig ../native_system_bell.zig ../native_titlebar.zig ../native_dialog.zig ../native_xdg_foreign.zig ../native_foreign.zig ../native_foreign_manager.zig ../native_workspace_manager.zig ../native_docks.zig ../native_headless.zig ../native_visibility.zig ../native_protocols.zig ../native_pacing.zig ../native_feedback.zig ../native_pixels.zig ../native_resource.zig ../native_viewport.zig ../native_hints.zig ../native_scale.zig
$(server): $(scene_sources) $(if $(gpu_headers),../native_dmabuf.zig ../native_dmabuf_buffer.zig ../native_timeline.zig ../native_gles.zig ../native_gles_timing.zig ../native_gles_image.zig ../native_gles_retired.zig ../native_upload_probe.zig ../native_gles_read.zig ../native_gles_row.zig $(wildcard ../native_vulkan*.zig)) $(out)/scene.zig ../xwayland_scale.zig ../output/auto_row.zig ../layer_layout.zig ../platform/mod.zig ../resize.zig ../platform/clock.zig ../platform/wake.zig $(common) Makefile
	zig build-exe $(ZIG_FLAGS) --dep native_scene --dep platform $(band_ui_dep) --dep desktop_model -Mroot=../native_headless.zig -Mplatform=../platform/mod.zig -Mnative_scene=$(out)/scene.zig $(band_ui_modules) $(common) -lc $(shell pkg-config --libs $(libs)) -femit-bin=$@ -Mdesktop_model=../desktop_model/mod.zig

scene_protocols := capture-source capture-copy color-management layer-shell security-context session-lock xdg server-decoration xdg-decoration system-bell xdg-dialog titlebar-tabs xdg-foreign-v1 xdg-foreign-v2 ext-foreign-list wlr-foreign ext-workspace fifo commit-timing presentation-protocol viewporter single-pixel-buffer alpha-modifier tearing-control content-type fractional-scale xdg-output
scene_headers := $(foreach name,$(scene_protocols),$(out)/$(name)-server.h)
ifeq ($(xwayland),1)
scene_headers += $(out)/xwayland-shell-server.h
endif
idle_objects := $(out)/ext-idle-notify.o $(out)/idle-inhibit.o $(out)/shortcuts-inhibit.o $(out)/pointer-gestures.o
pointer_protocols := pointer-constraints relative-pointer pointer-warp
pointer_objects := $(addprefix $(out)/,$(addsuffix .o,$(pointer_protocols)))
$(protocol_objects) $(pointer_objects) $(idle_objects) $(out)/primary-selection.o $(out)/ext-data-control.o $(out)/cursor-shape.o $(out)/tablet.o $(out)/xdg-activation.o $(out)/text-input.o $(out)/input-method.o $(out)/virtual-keyboard.o $(out)/virtual-pointer.o $(out)/output-management.o: $(out)/%.o: $(out)/%.c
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
$(eval $(call protocol,pointer-gestures,$(protocols)/unstable/pointer-gestures/pointer-gestures-unstable-v1.xml))
$(eval $(call protocol,idle-inhibit,$(protocols)/unstable/idle-inhibit/idle-inhibit-unstable-v1.xml))
$(eval $(call protocol,shortcuts-inhibit,$(protocols)/unstable/keyboard-shortcuts-inhibit/keyboard-shortcuts-inhibit-unstable-v1.xml))
$(eval $(call protocol,ext-data-control,$(protocols)/staging/ext-data-control/ext-data-control-v1.xml))
$(eval $(call protocol,primary-selection,$(protocols)/unstable/primary-selection/primary-selection-unstable-v1.xml))
$(eval $(call protocol,pointer-constraints,$(protocols)/unstable/pointer-constraints/pointer-constraints-unstable-v1.xml))
$(eval $(call protocol,relative-pointer,$(protocols)/unstable/relative-pointer/relative-pointer-unstable-v1.xml))
$(eval $(call protocol,pointer-warp,$(protocols)/staging/pointer-warp/pointer-warp-v1.xml))
$(eval $(call protocol,text-input,$(protocols)/unstable/text-input/text-input-unstable-v3.xml))
$(eval $(call protocol,input-method,../../protocol/input-method-unstable-v2.xml))
$(eval $(call protocol,virtual-pointer,../../protocol/wlr-virtual-pointer-unstable-v1.xml))
$(eval $(call protocol,output-management,../../protocol/wlr-output-management-unstable-v1.xml))
$(eval $(call protocol,virtual-keyboard,../../protocol/virtual-keyboard-unstable-v1.xml))
$(eval $(call protocol,xdg-activation,$(protocols)/staging/xdg-activation/xdg-activation-v1.xml))
$(eval $(call protocol,capture-source,$(protocols)/staging/ext-image-capture-source/ext-image-capture-source-v1.xml))
$(eval $(call protocol,capture-copy,$(protocols)/staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml))
$(eval $(call protocol,session-lock,$(protocols)/staging/ext-session-lock/ext-session-lock-v1.xml))
$(eval $(call protocol,xwayland-shell,$(protocols)/staging/xwayland-shell/xwayland-shell-v1.xml))
$(eval $(call protocol,security-context,$(protocols)/staging/security-context/security-context-v1.xml))
$(eval $(call protocol,ext-foreign-list,$(protocols)/staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml))
$(eval $(call protocol,ext-workspace,$(protocols)/staging/ext-workspace/ext-workspace-v1.xml))
$(eval $(call protocol,wlr-foreign,../../protocol/wlr-foreign-toplevel-management-unstable-v1.xml))
$(eval $(call protocol,server-decoration,../../protocol/server-decoration.xml))
$(eval $(call protocol,titlebar-tabs,../../protocol/rediwm-titlebar-tabs-v1.xml))
$(eval $(call protocol,system-bell,$(protocols)/staging/xdg-system-bell/xdg-system-bell-v1.xml))
$(eval $(call protocol,xdg-decoration,$(protocols)/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml))
$(eval $(call protocol,tearing-control,$(protocols)/staging/tearing-control/tearing-control-v1.xml))
$(eval $(call protocol,content-type,$(protocols)/staging/content-type/content-type-v1.xml))
$(eval $(call protocol,xdg-dialog,$(protocols)/staging/xdg-dialog/xdg-dialog-v1.xml))
$(eval $(call protocol,xdg-foreign-v1,$(protocols)/unstable/xdg-foreign/xdg-foreign-unstable-v1.xml))
$(eval $(call protocol,xdg-foreign-v2,$(protocols)/unstable/xdg-foreign/xdg-foreign-unstable-v2.xml))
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

seat_protocols := primary-selection ext-data-control text-input input-method virtual-keyboard virtual-pointer output-management cursor-shape xdg-activation ext-idle-notify idle-inhibit shortcuts-inhibit pointer-gestures
seat_headers := $(foreach name,$(pointer_protocols),$(out)/$(name)-client.h $(out)/$(name)-server.h) $(out)/text-input-client.h $(out)/cursor-shape-client.h $(foreach name,$(seat_protocols),$(out)/$(name)-server.h)
seat_headers += $(foreach name,xdg viewporter fractional-scale presentation-protocol $(if $(gpu_headers),linux-dmabuf),$(out)/$(name)-client.h)
nested_objects := $(pointer_objects) $(idle_objects) $(out)/primary-selection.o $(out)/ext-data-control.o $(out)/text-input.o $(out)/input-method.o $(out)/virtual-keyboard.o $(out)/virtual-pointer.o $(out)/output-management.o $(out)/xdg-activation.o $(out)/cursor-shape.o $(out)/tablet.o
.PHONY: nested
nested: $(out)/rediwm-native-nested

$(out)/rediwm-native-nested: ../native_nested_output.zig ../native_nested_frame.zig ../native_frame_receipt.zig ../native_nested_shm.zig ../native_nested_dma.zig ../native_seat.zig ../native_seat_focus.zig ../native_pointer.zig ../native_pointer_constraints.zig ../native_seat_grab.zig ../native_seat_input.zig ../native_seat_windows.zig ../native_switcher.zig ../switcher/cover_flow_order.zig ../taskbar/window_list.zig ../native_drag.zig ../native_gestures.zig ../native_clipboard.zig ../clipboard_formats.zig ../capture/clipboard_grant.zig ../native_text.zig ../native_seat_protocols.zig ../native_activation.zig ../native_idle.zig ../native_shortcuts_inhibit.zig ../native_virtual_pointer.zig ../native_cursor.zig ../native_touch.zig ../native_scroll.zig ../native_serial.zig $(out)/seat.zig ../native_nested.zig ../platform/login_io.zig $(scene_sources) ../xwayland_scale.zig ../output/auto_row.zig ../layer_layout.zig ../platform/mod.zig ../resize.zig ../platform/clock.zig ../platform/wake.zig $(nested_objects) $(common) Makefile
	zig build-exe $(ZIG_FLAGS) --dep native_scene --dep platform $(band_ui_dep) --dep desktop_model -Mroot=../native_nested.zig -Mplatform=../platform/mod.zig -Mnative_scene=$(out)/seat.zig $(band_ui_modules) $(nested_objects) $(common) -lc $(shell pkg-config --libs $(libs) wayland-client) -femit-bin=$@ -Mdesktop_model=../desktop_model/mod.zig

.PHONY: archive
archive: $(gpu_headers) $(scene_headers) $(seat_headers) $(out)/librediwm-native.a
$(out)/librediwm-native.a: $(nested_objects) $(common)
	$(RM) $@
	$(AR) rcs $@ $^

.DELETE_ON_ERROR:
$(out)/scene.zig: ../ribbon.h $(gpu_headers) $(wildcard *.h) ../surface_transform.h $(scene_headers) server.h $(node_headers) ../surface_layout.h Makefile | $(out)
	zig translate-c -lc $(scene_flags) $(shell pkg-config --cflags $(libs)) -I$(out) protocols.h > $@

.PHONY: frame-test-object
frame-test-object: $(out)/scene.zig
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_frame.zig -Mnative_scene=$< -femit-bin=$(out)/frame-test.o -Mdesktop_model=../desktop_model/mod.zig

$(out)/seat.zig: $(gpu_headers) $(wildcard *.h) $(scene_headers) $(seat_headers) ../surface_transform.h $(node_headers) ../surface_layout.h Makefile | $(out)
	zig translate-c -lc $(scene_flags) $(shell pkg-config --cflags $(libs) wayland-client) -I$(out) bindings.h > $@

# Managed-seat modules see the libinput and DRM types as well.
direct_libs := libdrm gbm libinput libseat libudev xkbcommon
$(out)/direct.zig: $(wildcard *.h) $(scene_headers) $(seat_headers) ../surface_transform.h $(node_headers) ../surface_layout.h Makefile | $(out)
	set -eu; tmp="$@.$$$$"; trap 'rm -f "$$tmp"' EXIT; \
	zig translate-c -lc $(scene_flags) -DREDIWM_NATIVE_KMS=1 $(shell pkg-config --cflags wayland-server wayland-client pixman-1 $(direct_libs)) -I$(out) bindings.h > "$$tmp"; \
	test -s "$$tmp"; mv -f "$$tmp" "$@"

$(out)/direct-%-test.o: ../native_direct_%.zig ../native_test_typing.zig ../native_test_key_lease.zig ../native_test_scroll_lease.zig ../native_resource.zig ../native_state_note.zig ../libinput_extended.zig $(out)/direct.zig
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=$< -Mnative_scene=$(out)/direct.zig -femit-bin=$@ -Mdesktop_model=../desktop_model/mod.zig

# The fixture replaces libdrm. No device node is opened.
$(out)/kms.zig: $(out)/direct.zig $(out)/linux-dmabuf-client.h $(out)/linux-dmabuf-server.h $(out)/syncobj-server.h sync.h $(wildcard ../platform/*.h)
	zig translate-c -lc -DREDIWM_NATIVE_GPU=1 -DREDIWM_NATIVE_KMS=1 $(shell pkg-config --cflags wayland-server wayland-client pixman-1 $(direct_libs)) -I$(out) bindings.h > $@

.PHONY: test-kms
test-kms: $(out)/kms.zig
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_kms_modules.zig -Mnative_scene=$< -femit-bin=$(out)/kms-modules-test.o $(shell pkg-config --libs wayland-server pixman-1) -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep kms_refusals --dep desktop_model -Mroot=../../tests/native_scene/kms_outputs.zig --dep native_scene -Mkms_refusals=../native_kms_refusals.zig -Mnative_scene=$< $(out)/kms-modules-test.o $(shell pkg-config --libs wayland-server pixman-1) -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep kms_overlay -Mroot=../../tests/native_scene/overlay_backdrop.zig --dep native_scene --dep platform --dep desktop_model -Mkms_overlay=../native_kms_overlay.zig -Mplatform=../platform/mod.zig -Mnative_scene=$< $(shell pkg-config --libs pixman-1) -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_kms_repair.zig -Mnative_scene=$< -Mdesktop_model=../desktop_model/mod.zig

# The native band is analyzed both as the root and underneath a fixture
# importing the desktop module. These are compile-only, independent of DRM.
.PHONY: test-band-module-graph
test-band-module-graph: $(out)/seat.zig
	zig test $(ZIG_FLAGS) -fno-emit-bin -lc --dep native_scene $(band_ui_dep) --dep desktop_model -Mroot=../native_band.zig -Mnative_scene=$< $(band_ui_modules) -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -fno-emit-bin -lc --dep desktop $(band_ui_dep) --dep desktop_model -Mroot=../../tests/native_scene/band_module_graph.zig --dep native_scene $(band_ui_dep) --dep desktop_model -Mdesktop=../native_band.zig -Mnative_scene=$< $(band_ui_modules) -Mdesktop_model=../desktop_model/mod.zig

.PHONY: test-transactions
test-transactions: $(out)/seat.zig $(out)/node.o $(foreach name,$(scene_protocols),$(out)/$(name).o) | test-band-module-graph
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene $(band_ui_dep) --dep desktop_model -Mroot=../native_transactions_test.zig -Mnative_scene=$< $(band_ui_modules) -femit-bin=$(out)/transactions-test.o -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../../tests/native_scene/transactions.zig -Mnative_scene=$< $(out)/transactions-test.o $(filter %.o,$^) $(shell pkg-config --libs wayland-client wayland-server pixman-1) -Mdesktop_model=../desktop_model/mod.zig

.PHONY: test-shell test-server
# The border of a window brings in the window protocols.
test-shell test-server: $(out)/server-decoration.o $(out)/xdg-decoration.o
test-server: replay_builder := python3 ../../tests/native_scene/server_object.py
test-shell test-server: test-%: $(out)/seat.zig $(out)/node.o $(out)/xdg.o
	$(replay_builder) zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene $(band_ui_dep) --dep desktop_model -Mroot=../native_$*.zig -Mnative_scene=$< $(band_ui_modules) -femit-bin=$(out)/$*-test.o -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene $(if $(filter shell,$*),--dep battery_decoration) --dep desktop_model -Mroot=../../tests/native_scene/$*.zig -Mnative_scene=$< $(if $(filter shell,$*),-Mbattery_decoration=../taskbar/native_battery_decoration.zig) $(out)/$*-test.o $(filter %.o,$^) $(shell pkg-config --libs wayland-server pixman-1) -Mdesktop_model=../desktop_model/mod.zig
	$(if $(filter shell,$*),zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_shell_raster.zig -Mnative_scene=$< $(out)/node.o $(shell pkg-config --libs wayland-server pixman-1) -Mdesktop_model=../desktop_model/mod.zig,:)

nested_test_protocols := $(addprefix $(out)/,$(addsuffix .o,xdg viewporter fractional-scale presentation-protocol linux-dmabuf))
.PHONY: test-nested test-nested-gpu
test-nested: $(out)/seat.zig
test-nested-gpu: $(out)/kms.zig
test-nested test-nested-gpu: $(nested_test_protocols)
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_nested_output.zig -Mnative_scene=$(filter %.zig,$^) -femit-bin=$(out)/$@.o -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../../tests/native_scene/nested.zig -Mnative_scene=$(filter %.zig,$^) $(out)/$@.o $(filter %.o,$^) $(shell pkg-config --libs wayland-client wayland-server pixman-1) -Mdesktop_model=../desktop_model/mod.zig

# Records calls into a fake EGL and GL. The driver libraries are not linked.
$(out)/gles.zig: $(out)/seat.zig gles.h $(out)/linux-dmabuf-client.h $(out)/linux-dmabuf-server.h $(out)/syncobj-server.h sync.h ../scene_dma_image.h ../scene_program_build.h gles_card_target.h gles_card.h ../scene_card_projection.h ../scene_card_uniforms.h ../scene_pass_uniform.h ../scene_quad.h $(out)/gles_sources.h
	zig translate-c -lc -DREDIWM_NATIVE_GPU=1 -DREDIWM_NATIVE_GLES=1 $(shell pkg-config --cflags wayland-server wayland-client pixman-1 libdrm gbm egl glesv2) -I$(out) bindings.h > $@


# The fake driver fixtures provide the scene-node exports themselves. Link
# only the real shared pure sector predicate, not the duplicate node.o.
$(out)/sector-validate-test.o: ../../tests/native_scene/sector_validate.c ../scene_sector.h Makefile | $(out)
	$(CC) $(CPPFLAGS) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -fPIC -c $< -o $@

.PHONY: test-gles
test-gles: $(out)/gles.zig $(out)/sector-validate-test.o
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_gles.zig -Mnative_scene=$< -femit-bin=$(out)/gles-test.o -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../../tests/native_scene/gles.zig -Mnative_scene=$< $(out)/gles-test.o $(out)/sector-validate-test.o $(shell pkg-config --libs wayland-client wayland-server pixman-1) -lm -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_overlay_reuse.zig -Mnative_scene=$< -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene -Mroot=../native_backdrop.zig -Mnative_scene=$(out)/seat.zig $(shell pkg-config --libs pixman-1)
	zig test $(ZIG_FLAGS) ../native_upload_probe.zig
	zig test $(ZIG_FLAGS) ../native_client_sampling.zig

$(out)/vulkan.zig: vulkan_replay.h ../ribbon.h $(out)/seat.zig $(out)/linux-dmabuf-client.h $(out)/linux-dmabuf-server.h $(out)/syncobj-server.h sync.h ../vk/dma_layout.h ../vk/pipeline_build.h ../scene_quad.h $(out)/shader_modules.h
	zig translate-c -lc -DREDIWM_NATIVE_GPU=1 -DREDIWM_NATIVE_VULKAN=1 $(shell pkg-config --cflags wayland-server wayland-client pixman-1 libdrm gbm vulkan) -I$(out) vulkan_replay.h > $@

.PHONY: test-vulkan
test-vulkan: $(out)/vulkan.zig $(out)/sector-validate-test.o
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep platform --dep desktop_model -Mroot=../native_vulkan_replay.zig -Mnative_scene=$< -Mplatform=../platform/mod.zig -femit-bin=$(out)/vulkan-test.o -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../../tests/native_scene/vulkan.zig -Mnative_scene=$< $(out)/vulkan-test.o $(out)/sector-validate-test.o $(shell pkg-config --libs wayland-client wayland-server pixman-1) -lm -Mdesktop_model=../desktop_model/mod.zig

# Unlike the recordings above, these draw on the installed driver.
.PHONY: test-gles-backdrop test-vulkan-backdrop
test-gles-backdrop: driver_libs := egl glesv2 gbm libdrm
test-vulkan-backdrop: driver_libs := vulkan gbm libdrm
test-gles-backdrop test-vulkan-backdrop: test-%-backdrop: test-%
	zig test $(ZIG_FLAGS) -lc --dep native_scene -Mroot=../../tests/native_scene/backdrop_pixels.zig -Mnative_scene=$(out)/$*.zig $(out)/$*-test.o $(shell pkg-config --libs wayland-client wayland-server pixman-1 $(driver_libs))

# A stand-in Xwayland reports what it inherits. No display is opened.
.PHONY: test-xlaunch
test-xlaunch: | $(out)
	$(CC) $(CFLAGS) -std=c11 -Wall -Wextra -Werror ../../tests/native_scene/xlaunch_peer.c -o $(out)/xlaunch-peer
	zig translate-c -lc $(shell pkg-config --cflags xau) xserver.h > $(out)/xserver.zig
	REDIWM_NATIVE_XLAUNCH_PEER="$(abspath $(out))/xlaunch-peer" zig test $(ZIG_FLAGS) -lc --dep launch --dep c_xserver --dep desktop_model -Mroot=../../tests/native_scene/xlaunch.zig --dep c_xserver -Mlaunch=../native_xserver_launch.zig -Mc_xserver=$(out)/xserver.zig $(shell pkg-config --libs xau) -Mdesktop_model=../desktop_model/mod.zig

# The fixtures replace the XCB library. No X server is contacted.
$(out)/x11.zig: $(out)/seat.zig xselection.h $(out)/xwayland-shell-server.h
	zig translate-c -lc -DREDIWM_NATIVE_XWAYLAND=1 $(shell pkg-config --cflags wayland-server wayland-client pixman-1 xcb xcb-composite xcb-xfixes) -I$(out) bindings.h > $@

.PHONY: test-xwm
test-xwm: $(out)/x11.zig $(out)/xwayland-shell.o
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_xwm.zig -Mnative_scene=$< -femit-bin=$(out)/xwm-test.o -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../../tests/native_scene/xwm.zig -Mnative_scene=$< $(out)/xwm-test.o $(filter %.o,$^) $(shell pkg-config --libs wayland-server) -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) ../native_xwm_mode.zig

.PHONY: test-xselection
test-xselection: $(out)/x11.zig
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_xselection.zig -Mnative_scene=$< -femit-bin=$(out)/xselection-test.o -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../../tests/native_scene/xselection.zig -Mnative_scene=$< $(out)/xselection-test.o $(shell pkg-config --libs wayland-server) -Mdesktop_model=../desktop_model/mod.zig

.PHONY: test-capture
test-capture: $(out)/seat.zig $(out)/ext-foreign-list.o $(out)/capture-source.o $(out)/capture-copy.o
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_capture.zig -Mnative_scene=$< -femit-bin=$(out)/capture-test.o -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../../tests/native_scene/capture.zig -Mnative_scene=$< $(out)/capture-test.o $(filter %.o,$^) $(shell pkg-config --libs wayland-server pixman-1) -Mdesktop_model=../desktop_model/mod.zig

# Replays use a dummy keymap descriptor. Isolate stdin and inherited FDs so
# their recorded traces do not depend on the invoking terminal or test runner.
.PHONY: test-seat test-pointer
test-seat: seat_test_root := ../native_seat_test.zig
test-seat test-pointer: test-%: $(out)/seat.zig $(pointer_objects)
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene $(if $(seat_test_root),$(band_ui_dep)) --dep desktop_model -Mroot=$(or $(seat_test_root),../native_$*.zig) -Mnative_scene=$< $(if $(seat_test_root),$(band_ui_modules)) -femit-bin=$(out)/$*-test.o -Mdesktop_model=../desktop_model/mod.zig
	python3 -c 'import subprocess, sys; sys.exit(subprocess.run(sys.argv[1:], stdin=subprocess.DEVNULL, close_fds=True).returncode)' zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../../tests/native_scene/$*.zig -Mnative_scene=$< $(out)/$*-test.o $(filter %.o,$^) $(shell pkg-config --libs wayland-client wayland-server pixman-1) -Mdesktop_model=../desktop_model/mod.zig


# Real relative-pointer and frame events on private Wayland socketpairs.
# No renderer, actual device, Wine process, or desktop session is involved.
.PHONY: test-locked-relative-frame
test-locked-relative-frame: $(out)/seat.zig $(pointer_objects)
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_pointer.zig -Mnative_scene=$< -femit-bin=$(out)/locked-frame-impl.o -Mdesktop_model=../desktop_model/mod.zig
	$(CC) $(CPPFLAGS) $(CFLAGS) -UNDEBUG -std=c11 -Wall -Wextra -Werror -I. -I$(out) ../../tests/native_scene/locked_relative_frame.c $(out)/locked-frame-impl.o $(filter %.o,$^) $(shell pkg-config --cflags --libs wayland-client wayland-server pixman-1) -pthread -o $(out)/locked-frame-test
	python3 -c 'import subprocess, sys; sys.exit(subprocess.run(sys.argv[1:], stdin=subprocess.DEVNULL, close_fds=True, timeout=15).returncode)' $(out)/locked-frame-test

# Fake syncobj and renderer calls, real descriptors. No device node is opened.
.PHONY: test-dmabuf
test-dmabuf: $(out)/kms.zig $(out)/linux-dmabuf.o $(out)/syncobj.o
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep platform --dep desktop_model -Mroot=../native_dmabuf.zig -Mnative_scene=$< -Mplatform=../platform/mod.zig -femit-bin=$(out)/dmabuf-test.o -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../../tests/native_scene/dmabuf.zig -Mnative_scene=$< $(out)/dmabuf-test.o $(filter %.o,$^) $(shell pkg-config --libs wayland-server pixman-1) --test-no-exec -femit-bin=$(out)/dmabuf-test -Mdesktop_model=../desktop_model/mod.zig
	# The format table uses a temporary file in the working directory.
	cd $(out) && ./dmabuf-test

.PHONY: test-serial test-scroll
test-serial test-scroll: test-%: $(out)/seat.zig
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene --dep desktop_model -Mroot=../native_$*.zig -Mnative_scene=$< -femit-bin=$(out)/$*-test.o -Mdesktop_model=../desktop_model/mod.zig
	$(CC) -UNDEBUG -I. ../../tests/native_scene/$*.c $(out)/$*-test.o $(shell pkg-config --cflags --libs wayland-client wayland-server pixman-1) -o $(out)/$*-test
	$(out)/$*-test


# Real ordinary/data-control clients on private Wayland socketpairs. No display,
# browser, desktop clipboard, or renderer is involved.
.PHONY: test-clipboard-source
test-clipboard-source: $(out)/seat.zig $(out)/ext-data-control-client.h $(out)/ext-data-control.o $(out)/primary-selection.o $(out)/security-context.o
	zig build-obj -fcompiler-rt $(ZIG_FLAGS) -lc --dep native_scene -Mroot=../native_clipboard.zig -Mnative_scene=$< -femit-bin=$(out)/clipboard-source-test.o
	zig build-obj $(ZIG_FLAGS) -lc --dep native_scene -Mroot=../native_serial.zig -Mnative_scene=$< -femit-bin=$(out)/clipboard-serial-test.o
	$(CC) $(CPPFLAGS) $(CFLAGS) -UNDEBUG -std=c11 -Wall -Wextra -Werror -I. -I$(out) ../../tests/native_scene/clipboard_source.c $(out)/clipboard-source-test.o $(out)/clipboard-serial-test.o $(filter %.o,$^) $(shell pkg-config --cflags --libs wayland-client wayland-server pixman-1) -pthread -o $(out)/clipboard-source-test
	python3 -c 'import subprocess, sys; sys.exit(subprocess.run(sys.argv[1:], stdin=subprocess.DEVNULL, close_fds=True, timeout=15).returncode)' $(out)/clipboard-source-test

.PHONY: test-protocols
test-protocols: $(out)/seat.zig $(out)/tablet.o $(out)/node.o $(foreach name,$(scene_protocols) $(seat_protocols),$(out)/$(name).o)
	zig build-obj $(ZIG_FLAGS) -lc --dep native_scene $(band_ui_dep) --dep desktop_model -Mroot=../native_seat_protocols.zig -Mnative_scene=$< $(band_ui_modules) -femit-bin=$(out)/protocols-test.o -Mdesktop_model=../desktop_model/mod.zig
	zig test $(ZIG_FLAGS) -lc --dep native_scene --dep snap_model --dep desktop_model -Mroot=../../tests/native_scene/protocols.zig -Mnative_scene=$< -Msnap_model=../snap_model.zig $(out)/protocols-test.o $(filter %.o,$^) $(shell pkg-config --libs wayland-client wayland-server pixman-1) -Mdesktop_model=../desktop_model/mod.zig

.PHONY: test-switcher-sector
test-switcher-sector: $(out)/seat.zig $(out)/node.o
	zig test $(ZIG_FLAGS) -lc --dep native_scene -Mroot=../native_switcher_sector_test.zig -Mnative_scene=$< $(out)/node.o $(shell pkg-config --libs wayland-server pixman-1)

.PHONY: test-switcher-polar
test-switcher-polar: $(out)/seat.zig $(out)/sector-validate-test.o
	zig build-lib -dynamic $(ZIG_FLAGS) -lc --dep native_scene -Mroot=../native_sector_shader_test.zig -Mnative_scene=$< $(out)/sector-validate-test.o $(shell pkg-config --libs pixman-1) -lm -femit-bin=$(out)/sector-coords.so
	python3 -B ../../tests/native_scene/sector_shader_pixels.py --polar $(abspath $(out)/sector-coords.so)

.PHONY: test-switcher-hub
test-switcher-hub:
	zig test $(ZIG_FLAGS) -lc $(band_ui_dep) -Mroot=../native_hub_test.zig $(band_ui_modules)

.PHONY: test-switcher-card
test-switcher-card: $(out)/gles_sources.h $(out)/draw_uniforms.h
	$(CC) -std=c11 -I. -I$(out) ../../tests/native_scene/cover_flow_pixels.c $(shell pkg-config --cflags --libs egl glesv2) -lm -o $(out)/cover-flow-pixels
	EGL_PLATFORM=surfaceless LIBGL_ALWAYS_SOFTWARE=1 $(out)/cover-flow-pixels

.PHONY: test-switcher-composite
test-switcher-composite: $(out)/gles_sources.h $(out)/draw_uniforms.h
	$(CC) -std=c11 -I. -I$(out) ../../tests/native_scene/card_composite.c $(shell pkg-config --cflags --libs egl glesv2) -lm -o $(out)/card-composite
	EGL_PLATFORM=surfaceless LIBGL_ALWAYS_SOFTWARE=1 $(out)/card-composite

.PHONY: test-switcher-retained
test-switcher-retained: $(out)/gles.zig $(out)/node.o
	zig build-obj -ffunction-sections -fcompiler-rt -lc --dep native_scene --dep ui --dep desktop_model -Mroot=../native_card_test.zig -Mnative_scene=$< $(band_ui_modules) -Mdesktop_model=../desktop_model/mod.zig -femit-bin=$(out)/card-retained.o
	$(CC) -Wl,--gc-sections -I.. ../../tests/native_scene/card_retained.c $(out)/card-retained.o $(out)/node.o $(shell pkg-config --cflags --libs egl glesv2 wayland-server pixman-1) -lm -o $(out)/card-retained
	EGL_PLATFORM=surfaceless LIBGL_ALWAYS_SOFTWARE=1 $(out)/card-retained

.PHONY: test-inactive
test-inactive: $(out)/seat.zig
	zig run $(ZIG_FLAGS) -lc $(shell pkg-config --libs wayland-server) --dep native_scene --dep ui --dep config --dep desktop_model -Mroot=../native_inactive_test.zig -Mnative_scene=$< --dep platform $(band_ui_modules) --dep ui --dep desktop_model -Mconfig=../config/mod.zig -Mdesktop_model=../desktop_model/mod.zig -Mplatform=../platform/mod.zig
	zig test $(ZIG_FLAGS) ../window_appearance.zig

.PHONY: test-shadow
test-shadow: $(out)/seat.zig $(out)/node.o
	zig run $(ZIG_FLAGS) -lc $(shell pkg-config --libs wayland-server pixman-1) $(out)/node.o --dep native_scene --dep ui --dep desktop_model -Mroot=../native_shadow_test.zig -Mnative_scene=$< $(band_ui_modules) -Mdesktop_model=../desktop_model/mod.zig
