# RediWM Development Guidelines (Zig 0.17.0)

## Environment & Workflow
- Target Zig version is strictly **0.17.0**. Do NOT use Zig 0.13–0.16 idioms.
- Always run `zig build` or `zig test` after modifying `.zig` files to verify compilation.
- Run `zig fmt` before finishing edits.

## Mandatory Zig 0.17 Breaking Changes
- **No `@cImport`:** `@cImport` was removed in 0.17. Use existing C translation modules or `b.addTranslateC` in `build.zig` (`wlroots 0.20`, `wayland`, `pixman`, `cairo`, etc.).
- **No `errdefer` captures:** `errdefer |err| { ... }` was removed. Handle errors directly or via wrapper functions.
- **No `void{}` or `**` for arrays:** Use `{}` instead of `void{}`. Replace `[N]T ** M` array multiplication with `@splat(...)`.
- **Allocators:** `std.heap.DebugAllocator` was replaced by `std.heap.SafeAllocator`.
- **Builtins & Stdlib:**
  - `std.builtin` is now `std.lang`.
  - `@intFromEnum` / `@enumFromInt` are deprecated; use `@backingInt` / `@fromBackingInt`.
  - `@hasDecl` only returns `true` for `pub` declarations.
- **`build.zig` (Configurer/Maker Split):**
  - Use `b.root` instead of `b.build_root`.
  - Use `run_cmd.addPassthruArgs()` instead of manually checking `b.args`.
  - Use `b.pathList(&.{ ... })` for path slices and `findProgramLazy()` instead of `findProgram()`.

## RediWM Architecture & Testing
- **Stack:** Zig **0.17.0**, **wlroots 0.20**, Wayland / `wayland-protocols`, `xkbcommon`, `libxcb`, `pixman`, FreeType, HarfBuzz, Fontconfig, PangoCairo, `libinput`, PipeWire, OpenGL ES 2.0 (default) & optional Vulkan SPIR-V shaders.
- **Process Boundary:** Compositor and desktop shell (taskbar, launcher, notifications, lock screen, OSD) run in the main compositor process. Native apps share RediWM's custom GLES2 UI toolkit but run as **separate processes**—keep compositor-only state isolated from standalone app code.
- **Performance:** Keep memory footprint and idle CPU minimal; avoid unnecessary per-frame allocations in render loops or spring-physics animations.
- **Compile & test:** Run `zig build` and `zig test` after edits. Use `-Doptimize=ReleaseSafe` when verifying performance or memory behavior.
- **Nested testing:** Launch nested inside an existing Wayland session via `zig build run -- foot` (do not run `scripts/install-session.sh` unless explicitly asked).
- **IPC Inspection:** RediWM exposes 100+ IPC commands via `rediwm-msg` for inspecting windows, zones, layouts, and screenshots. Synthetic input and pixel reads require `automation = true` in `[ipc]` or `REDIWM_IPC_AUTOMATION=1` (and are blocked while locked).
- **Large Codebase Navigation:** Search with targeted `grep`/`glob` patterns before reading files; avoid dumping large files into context.
