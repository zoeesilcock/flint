const std = @import("std");
const flint = @import("flint");
const sdl = flint.sdl.c;
const GameLib = flint.GameLib;
const imgui = if (INTERNAL) flint.imgui else struct {};

pub const std_options: std.Options = .{
    .log_level = if (INTERNAL) .info else .err,
};

const INTERNAL: bool = @import("build_options").internal;
const PLATFORM = @import("builtin").os.tag;
const LIB_BASE_NAME = @import("build_options").name;

const LIB_DEV_DIRECTORY = if (PLATFORM == .windows) "zig-out/bin/" else "zig-out/lib/";
const LIB_NAME =
    if (PLATFORM == .windows)
        LIB_BASE_NAME ++ ".dll"
    else if (PLATFORM == .macos)
        "lib" ++ LIB_BASE_NAME ++ ".dylib"
    else
        "lib" ++ LIB_BASE_NAME ++ ".so";

const WINDOW_DECORATIONS_WIDTH = if (PLATFORM == .windows) 0 else 0;
const WINDOW_DECORATIONS_HEIGHT = if (PLATFORM == .windows) 31 else 0;

var game: GameLib = .{};
var opt_dyn_lib: ?flint.os.LoadedLibrary = null;

const BuildStatus = enum(u8) {
    idle,
    running,
    succeeded,
    failed,
};

var build_check_thread: ?std.Thread = null;
var build_status: std.atomic.Value(BuildStatus) = .init(.idle);
var build_started_at: f64 = 0;
var change_queued: bool = false;
var dll_reload_queued: bool = false;
var dyn_lib_last_modified: i128 = 0;
var src_last_modified: i128 = 0;
var assets_last_modified: i128 = 0;
var code_last_modified: i128 = 0;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    loadDll(init.io, allocator) catch |err| {
        std.log.err("Failed to load the game library. Error: {t}", .{err});
        return err;
    };

    var game_settings: GameLib.Settings = game.getSettings();

    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO | sdl.SDL_INIT_EVENTS)) {
        @panic("SDL_Init failed.");
    }

    // Create window.
    var window_flags: sdl.SDL_WindowFlags = 0;
    if (game_settings.fullscreen) window_flags |= sdl.SDL_WINDOW_FULLSCREEN;
    if (game_settings.window_on_top) window_flags |= sdl.SDL_WINDOW_ALWAYS_ON_TOP;
    const window = flint.sdl.panicIfNull(sdl.SDL_CreateWindow(
        game_settings.title,
        @intCast(game_settings.window_width),
        @intCast(game_settings.window_height),
        window_flags,
    ), "Failed to create window.");

    // Position window.
    if (!game_settings.window_position.isDefault()) {
        const display_id = sdl.SDL_GetDisplayForWindow(window);
        const display_mode = sdl.SDL_GetCurrentDisplayMode(display_id);
        const window_offset_x: c_int = WINDOW_DECORATIONS_WIDTH;
        const window_offset_y: c_int = WINDOW_DECORATIONS_HEIGHT;

        var window_width: c_int = 0;
        var window_height: c_int = 0;
        flint.sdl.panic(
            sdl.SDL_GetWindowSizeInPixels(window, &window_width, &window_height),
            "Failed to get window size.",
        );

        var window_position_x: c_int = 0;
        var window_position_y: c_int = 0;
        flint.sdl.panic(
            sdl.SDL_GetWindowPosition(window, &window_position_x, &window_position_y),
            "Failed to get window position.",
        );

        window_position_x = switch (game_settings.window_position.horizontal) {
            .manual => game_settings.window_position.horizontal_position,
            .start => window_offset_x,
            .middle => @divFloor(display_mode[0].w - window_width - window_offset_x, 2),
            .end => display_mode[0].w - window_width - window_offset_x,
            .default => window_position_x,
        };

        window_position_y = switch (game_settings.window_position.vertical) {
            .manual => game_settings.window_position.vertical_position,
            .start => window_offset_y,
            .middle => @divFloor(display_mode[0].h - window_width - window_offset_y, 2),
            .end => display_mode[0].h - window_height - window_offset_y,
            .default => window_position_y,
        };

        _ = sdl.SDL_SetWindowPosition(window, window_position_x, window_position_y);
    }

    var game_renderer: ?*sdl.SDL_Renderer = null;
    var game_gpu_device: ?*sdl.SDL_GPUDevice = null;
    var backing_allocator = std.heap.page_allocator;
    var state: GameLib.GameStatePtr = undefined;
    var manage_imgui_lifecycle: bool = false;
    var internal_dependencies: GameLib.Dependencies.Internal = undefined;
    var memory_usage_window: ?*flint.internal.MemoryUsageWindow = null;
    var imgui_ini_filename: []const u8 = "";
    var time_scale: f64 = 1;
    var time: GameLib.Time = .{
        .time_scale = &time_scale,
    };
    var frame_start_time_ns: u64 = 0;
    var frame_start_time_s: f64 = 0;
    var frame_elapsed_time_ns: u64 = 0;
    var frame_elapsed_time_s: f64 = 0;
    var previous_frame_start_time_ns: u64 = 0;

    // Prepare dependencies.
    const dependency_set: GameLib.DependencySet = try game.getDependcyType();
    const game_gpa = backing_allocator.create(GameLib.DebugAllocator) catch
        @panic("Failed to initialize game allocator.");
    game_gpa.* = .init;
    var game_allocator: std.mem.Allocator = game_gpa.allocator();

    switch (dependency_set) {
        .Minimal => {
            // Nothing needs to be done here.
        },
        .Full2D => {
            game_renderer = flint.sdl.panicIfNull(
                sdl.SDL_CreateRenderer(window.?, null),
                "Failed to create renderer.",
            );
        },
        .Full3D => {
            game_gpu_device = flint.sdl.panicIfNull(sdl.SDL_CreateGPUDevice(
                sdl.SDL_GPU_SHADERFORMAT_SPIRV |
                    sdl.SDL_GPU_SHADERFORMAT_DXIL |
                    sdl.SDL_GPU_SHADERFORMAT_MSL |
                    sdl.SDL_GPU_SHADERFORMAT_METALLIB,
                true,
                null,
            ), "Failed to create GPU device");
            flint.sdl.panic(
                sdl.SDL_ClaimWindowForGPUDevice(game_gpu_device, window),
                "Failed to claim window for GPU device.",
            );
        },
    }

    if (INTERNAL and dependency_set.batteriesIncluded()) {
        const internal_gpa = (backing_allocator.create(GameLib.DebugAllocator) catch
            @panic("Failed to initialize game allocator."));
        internal_gpa.* = .init;
        var internal_allocator: std.mem.Allocator = internal_gpa.allocator();

        internal_dependencies = .{
            .allocator = &internal_allocator,
            .output = internal_allocator.create(flint.internal.DebugOutputWindow) catch
                @panic("Failed to allocate DebugOutputWindow."),
            .frame_timings_window = internal_allocator.create(flint.internal.FrameTimingsWindow) catch
                @panic("Failed to allocate FPSWindow."),
            .memory_usage_window = internal_allocator.create(flint.internal.MemoryUsageWindow) catch
                @panic("Failed to allocate MemoryUsageWindow."),
        };

        internal_dependencies.output.init(&internal_allocator);
        internal_dependencies.frame_timings_window.init(sdl.SDL_GetPerformanceFrequency());

        internal_dependencies.memory_usage_window.init();
        memory_usage_window = internal_dependencies.memory_usage_window;

        manage_imgui_lifecycle = true;
        initImgui(window.?, game_renderer, game_gpu_device, game_settings);
        internal_dependencies.imgui_context = imgui.context.?;

        imgui_ini_filename = try flint.fs.getFilePathAbsolute(init.io, "imgui.ini", internal_allocator);
        imgui.setIniFilename(@ptrCast(imgui_ini_filename));
    }

    // Init game with the requested dependencies.
    switch (dependency_set) {
        .Minimal => {
            state = game.initMinimal.?(.{
                .window = window.?,
            });
        },
        .Full2D => {
            const dependencies: GameLib.Dependencies.Full2D = .{
                .allocator = &game_allocator,
                .io = &init.io,
                .window = window.?,
                .renderer = game_renderer.?,
                .internal = internal_dependencies,
            };

            state = game.initFull2D.?(dependencies);
        },
        .Full3D => {
            const dependencies: GameLib.Dependencies.Full3D = .{
                .allocator = &game_allocator,
                .io = &init.io,
                .window = window.?,
                .gpu_device = game_gpu_device.?,
                .internal = internal_dependencies,
            };

            state = game.initFull3D.?(dependencies);
        },
    }

    if (INTERNAL) {
        initChangeTimes(allocator, init.io);
    }

    // Setup frame rate.
    if (game_settings.frame_rate.type == .vsync) {
        if (sdl.SDL_SetRenderVSync(game_renderer, @intCast(game_settings.frame_rate.vsync_interval)) == false) {
            std.log.info("Failed to enabled VSync: {s}", .{sdl.SDL_GetError()});
            if (game_settings.frame_rate.target_frame_rate > 0) {
                game_settings.frame_rate.type = .fixed;
                std.log.info(
                    "Frame rate type fallback: {t} at {d} fps",
                    .{ game_settings.frame_rate.type, game_settings.frame_rate.target_frame_rate },
                );
            } else {
                game_settings.frame_rate.type = .unconstrained;
                std.log.info("Frame rate type fallback: {t}", .{game_settings.frame_rate.type});
            }
        }
    }
    const target_frame_time_ns: u64 = if (game_settings.frame_rate.type == .fixed)
        @trunc(1_000_000_000 / @as(f32, @floatFromInt(game_settings.frame_rate.target_frame_rate)))
    else
        0;

    while (true) {
        frame_start_time_ns = sdl.SDL_GetTicksNS();
        frame_start_time_s = @as(f64, @floatFromInt(frame_start_time_ns)) / std.time.ns_per_s;
        frame_elapsed_time_ns = frame_start_time_ns - previous_frame_start_time_ns;
        frame_elapsed_time_s = @as(f64, @floatFromInt(frame_elapsed_time_ns)) / std.time.ns_per_s;

        std.debug.assert(std.math.isFinite(time_scale));
        time.delta_time = frame_elapsed_time_s * time_scale;
        time.time += time.delta_time;
        time.unscaled_delta_time = frame_elapsed_time_s;
        time.unscaled_time += time.unscaled_delta_time;

        if (INTERNAL) {
            internal_dependencies.frame_timings_window.addFrameTime(sdl.SDL_GetPerformanceCounter());

            const code_changed = codeHasChanged(allocator, init.io);
            var current_build_status = build_status.load(.acquire);
            if (code_changed or change_queued) {
                if (current_build_status == .idle) {
                    std.log.info("Code changed, rebuilding game library...", .{});
                    const build_process = try std.process.spawn(init.io, .{
                        .argv = &.{ "zig", "build", "-Dlib_only" },
                    });
                    build_started_at = @as(f64, @floatFromInt(sdl.SDL_GetTicksNS())) / std.time.ns_per_s;
                    build_status.store(.running, .release);
                    build_check_thread = try std.Thread.spawn(.{}, checkForBuildCompletion, .{ init.io, build_process });
                    change_queued = false;
                } else {
                    change_queued = true;
                }
            }

            current_build_status = build_status.load(.acquire);
            if (current_build_status == .succeeded or current_build_status == .failed) {
                const build_completed_at = @as(f64, @floatFromInt(sdl.SDL_GetTicksNS())) / std.time.ns_per_s;
                const build_duration = build_completed_at - build_started_at;
                std.log.info("Build {t} in {d:0.2}s.", .{ current_build_status, build_duration });

                if (build_check_thread) |thread| {
                    thread.join();
                    build_check_thread = null;
                }
                build_status.store(.idle, .release);
            }

            const assets_changed = assetsHaveChanged(allocator, init.io);
            const dll_changed = dllHasChanged(init.io);
            const should_reload_dll: bool =
                (dll_changed or dll_reload_queued) and
                (current_build_status == .succeeded or current_build_status == .idle);

            if (!should_reload_dll and dll_changed) {
                // Queue the DLL reload when the DLL change is identified before the build completion is identified.
                dll_reload_queued = true;
            }

            if (should_reload_dll or assets_changed) {
                game.willReload(state);

                if (should_reload_dll) {
                    dll_reload_queued = false;
                    if (manage_imgui_lifecycle) {
                        imgui.deinit();
                    }

                    unloadDll() catch unreachable;
                    loadDll(init.io, allocator) catch @panic("Failed to load the game lib.");

                    if (manage_imgui_lifecycle) {
                        initImgui(window.?, game_renderer, game_gpu_device, game_settings);
                        imgui.setIniFilename(@ptrCast(imgui_ini_filename));
                    }
                }

                // TODO: This is a workaround for a bug that happens when dealing with large Aseprite files where the
                // file is incomplete when read too soon after saving changes to it. This may need to be tuned to
                // handle bigger files, and would be more robust if we could know when the file was ready for reading.
                try std.Io.sleep(init.io, .fromMilliseconds(10), .awake);

                game.reloaded(state, imgui.context);
            }

            if (memory_usage_window) |memory_usage| {
                memory_usage.recordMemoryUsage(frame_start_time_s, game_gpa);
            }
        }

        if (!game.processInput(state)) {
            break;
        }

        game.tick(state, time);
        if (INTERNAL) {
            internal_dependencies.frame_timings_window.setFrameTime(.tick, sdl.SDL_GetPerformanceCounter());
        }

        game.draw(state);
        if (INTERNAL) {
            internal_dependencies.frame_timings_window.setFrameTime(.draw, sdl.SDL_GetPerformanceCounter());
        }

        if (game_settings.frame_rate.type == .fixed) {
            frame_elapsed_time_ns = sdl.SDL_GetTicksNS() - frame_start_time_ns;
            if (frame_elapsed_time_ns < target_frame_time_ns) {
                sdl.SDL_DelayNS(target_frame_time_ns - frame_elapsed_time_ns);
            }
        }

        if (INTERNAL) {
            internal_dependencies.frame_timings_window.setFrameTime(.end, sdl.SDL_GetPerformanceCounter());
        }

        previous_frame_start_time_ns = frame_start_time_ns;
    }

    game.deinit(state);

    if (INTERNAL and manage_imgui_lifecycle) {
        imgui.deinit();
    }

    if (game_gpu_device) |gpu_device| {
        sdl.SDL_ReleaseWindowFromGPUDevice(gpu_device, window);
        sdl.SDL_DestroyGPUDevice(gpu_device);
    }

    if (game_renderer) |renderer| {
        sdl.SDL_DestroyRenderer(renderer);
    }

    sdl.SDL_DestroyWindow(window);
    sdl.SDL_Quit();
}

fn initImgui(
    window: *sdl.SDL_Window,
    game_renderer: ?*sdl.SDL_Renderer,
    game_gpu_device: ?*sdl.SDL_GPUDevice,
    game_settings: GameLib.Settings,
) void {
    if (game_renderer) |renderer| {
        imgui.init(
            window,
            renderer,
            @floatFromInt(game_settings.window_width),
            @floatFromInt(game_settings.window_height),
        );
    } else if (game_gpu_device) |gpu_device| {
        imgui.initGPU(
            window,
            gpu_device,
            @floatFromInt(game_settings.window_width),
            @floatFromInt(game_settings.window_height),
        );
    }
}

fn checkForBuildCompletion(io: std.Io, child_process: std.process.Child) void {
    var process = child_process;
    const result = process.wait(io) catch |err| {
        std.log.err("Build process wait failed: {}", .{err});
        build_status.store(.failed, .release);
        return;
    };
    build_status.store(if (result.success()) .succeeded else .failed, .release);
}

fn initChangeTimes(allocator: std.mem.Allocator, io: std.Io) void {
    _ = dllHasChanged(io);
    _ = assetsHaveChanged(allocator, io);
    _ = codeHasChanged(allocator, io);
}

fn dllHasChanged(io: std.Io) bool {
    var result = false;
    const stat = std.Io.Dir.cwd().statFile(io, LIB_DEV_DIRECTORY ++ LIB_NAME, .{}) catch return false;
    if (stat.mtime.nanoseconds > dyn_lib_last_modified) {
        dyn_lib_last_modified = stat.mtime.nanoseconds;
        result = true;
    }
    return result;
}

fn assetsHaveChanged(allocator: std.mem.Allocator, io: std.Io) bool {
    return checkForChangesInDirectory(allocator, io, "assets", &assets_last_modified) catch false;
}

fn codeHasChanged(allocator: std.mem.Allocator, io: std.Io) bool {
    return checkForChangesInDirectory(allocator, io, "src", &code_last_modified) catch false;
}

fn checkForChangesInDirectory(allocator: std.mem.Allocator, io: std.Io, path: []const u8, last_change: *i128) !bool {
    var result = false;

    var directory = try flint.fs.openDirRelative(io, path, .{ .access_sub_paths = true, .iterate = true });
    defer directory.close(io);

    var walker = try directory.walk(allocator);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind == .file) {
            const stat = try directory.statFile(io, entry.path, .{});
            if (stat.mtime.nanoseconds > last_change.*) {
                last_change.* = stat.mtime.nanoseconds;
                result = true;
            }
        }
    }

    return result;
}

fn unloadDll() !void {
    if (opt_dyn_lib) |*dyn_lib| {
        flint.os.unloadLibrary(dyn_lib);
        opt_dyn_lib = null;
    } else {
        return error.AlreadyUnloaded;
    }
}

fn loadDll(io: std.Io, allocator: std.mem.Allocator) !void {
    if (opt_dyn_lib != null) return error.AlreadyLoaded;

    var lib_name: []const u8 = LIB_NAME;

    // For hot reloading the game library to work on Windows we need to load a copy of the library,
    // otherwise the zig build wouldn't be allowed to overwrite the .dll file.
    if (INTERNAL and PLATFORM == .windows) {
        // Only make a copy of the library if we are in the dev directory (zig-out/bin/ on Windows).
        if (flint.fs.fileExists(io, LIB_DEV_DIRECTORY ++ LIB_NAME)) {
            const temp_copy_name: []const u8 = LIB_BASE_NAME ++ "_temp.dll";
            var dev_directory = try std.Io.Dir.cwd().openDir(io, LIB_DEV_DIRECTORY, .{});
            try dev_directory.copyFile(LIB_NAME, dev_directory, temp_copy_name, io, .{});
            lib_name = temp_copy_name;
        }
    }

    var buffer: [1024]u8 = undefined;
    const lib_path: []const u8 = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ LIB_DEV_DIRECTORY, lib_name });
    // Try to load the game library from the dev directory first.
    opt_dyn_lib = flint.os.loadLibrary(lib_path, allocator) catch null;

    if (opt_dyn_lib == null) {
        // If not found leave it up to the RPath/DLL search order.
        opt_dyn_lib = flint.os.loadLibrary(lib_name, allocator) catch null;
    }

    if (opt_dyn_lib) |*dyn_lib| {
        std.log.info("Loading game library.", .{});
        try game.load(dyn_lib);
    } else {
        return error.LibraryNotFound;
    }
}
