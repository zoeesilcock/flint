//! This defines the API that your game library needs to implement, do so by defining each of these functions in your
//! game library (most likely the `root.zig` file) and marking them with `pub export`. All functions are required
//! except for the init functions, in that case you need to define exactly one of them depending on which dependency
//! type you want your game to be initialized with.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl.zig").c;
const os = @import("os.zig");
const imgui = if (INTERNAL) @import("imgui.zig").c else struct {
    pub const ImGuiContext: type = anyopaque;
};
const internal = if (INTERNAL) @import("internal.zig") else struct {
    pub const DebugOutputWindow: type = anyopaque;
    pub const FPSWindow: type = anyopaque;
    pub const MemoryUsageWindow: type = anyopaque;
};

// Build options.
const INTERNAL: bool = @import("build_options").internal;

// Types.
pub const DebugAllocator = std.heap.DebugAllocator(.{
    .enable_memory_limit = true,
    .retain_metadata = INTERNAL,
    .never_unmap = INTERNAL,
});
const GameLib = @This();

/// Settings that your game library can define.
pub const Settings = extern struct {
    title: [*c]const u8 = "Flint",
    window_width: u32 = if (INTERNAL) 800 else 1600,
    window_height: u32 = if (INTERNAL) 600 else 1200,
    window_floating: bool = INTERNAL,
    window_on_top: bool = INTERNAL,
    window_position: WindowPositionSetting = if (INTERNAL) .top_right else .default,
    fullscreen: bool = !INTERNAL,
    frame_rate: FrameRateSetting = .vsync(1),
};

const WindowPositionSettingType = enum(u32) {
    default,
    start,
    middle,
    end,
    manual,
};

const WindowPositionSetting = extern struct {
    horizontal: WindowPositionSettingType = .default,
    vertical: WindowPositionSettingType = .default,
    horizontal_position: i32 = 0,
    vertical_position: i32 = 0,

    pub const default: WindowPositionSetting = .{ .horizontal = .default, .vertical = .default };

    pub const top_left: WindowPositionSetting = .{ .horizontal = .start, .vertical = .start };
    pub const top_middle: WindowPositionSetting = .{ .horizontal = .middle, .vertical = .start };
    pub const top_right: WindowPositionSetting = .{ .horizontal = .end, .vertical = .start };

    pub const bottom_left: WindowPositionSetting = .{ .horizontal = .start, .vertical = .end };
    pub const bottom_middle: WindowPositionSetting = .{ .horizontal = .middle, .vertical = .end };
    pub const bottom_right: WindowPositionSetting = .{ .horizontal = .end, .vertical = .end };

    pub const middle_left: WindowPositionSetting = .{ .horizontal = .start, .vertical = .middle };
    pub const middle: WindowPositionSetting = .{ .horizontal = .middle, .vertical = .middle };
    pub const middle_right: WindowPositionSetting = .{ .horizontal = .end, .vertical = .middle };

    pub fn isDefault(self: WindowPositionSetting) bool {
        return self.horizontal == .default and self.vertical == .default;
    }

    pub fn manual(horizontal: i32, vertical: i32) WindowPositionSetting {
        return .{
            .horizontal = .manual,
            .horizontal_position = horizontal,
            .vertical = .manual,
            .vertical_position = vertical,
        };
    }
};

/// The type of frame rate that the executable applies. The `vsync` setting can fail, in that case it will  fall back
/// to `fixed` if a `target_frame_rate` has been specified, otherwise it will fall back to `unconstrained`.
///
/// * `vsync` uses `vsync_interval`, see `SDL_SetRenderVSync` for details on the values.
/// * `fixed` uses `target_frame_rate`.
/// * `unconstrained` applies no limit, this is useful if you want to control frame pacing manually.
const FrameRateSettingType = enum(u32) {
    vsync,
    fixed,
    unconstrained,
};

/// Used to configure the frame rate that the executable applies.
pub const FrameRateSetting = extern struct {
    type: FrameRateSettingType,
    vsync_interval: u32 = 0,
    target_frame_rate: u32 = 0,

    pub fn vsync(vsync_interval: u32) FrameRateSetting {
        return .{ .type = .vsync, .vsync_interval = vsync_interval };
    }

    pub fn vsyncOrUnconstrained(vsync_interval: u32) FrameRateSetting {
        return vsync(vsync_interval);
    }

    pub fn vsyncOrFixed(vsync_interval: u32, target_frame_rate: u32) FrameRateSetting {
        return .{ .type = .vsync, .vsync_interval = vsync_interval, .target_frame_rate = target_frame_rate };
    }

    pub fn fixed(target: u32) FrameRateSetting {
        return .{ .type = .fixed, .target_frame_rate = target };
    }

    pub fn unconstrained() FrameRateSetting {
        return .{ .type = .unconstrained };
    }
};

/// List of dependency sets available to receive on startup.
pub const DependencySet = enum(u32) {
    Minimal,
    Full2D,
    Full3D,

    pub fn batteriesIncluded(self: DependencySet) bool {
        return self == .Full2D or self == .Full3D;
    }
};

/// These structs define different sets of dependencies that can be provided to your library on startup.
pub const Dependencies = struct {
    /// A minimal set of dependencies, suitable when you want to do everything yourself.
    pub const Minimal = extern struct {
        window: *sdl.SDL_Window,
    };

    /// A batteries included set of dependencies for 2D rendering using an SDL renderer.
    pub const Full2D = extern struct {
        allocator: *std.mem.Allocator,
        io: *const std.Io,
        window: *sdl.SDL_Window,
        renderer: *sdl.SDL_Renderer,

        internal: Internal = undefined,
    };

    /// A batteries included set of dependencies for 2D/3D rendering using SDL GPU.
    pub const Full3D = extern struct {
        allocator: *std.mem.Allocator,
        io: *const std.Io,
        window: *sdl.SDL_Window,
        gpu_device: *sdl.SDL_GPUDevice,

        internal: Internal = undefined,
    };

    /// The internal dependencies included in the Full2D and Full3D dependency sets.
    pub const Internal = if (INTERNAL) extern struct {
        imgui_context: *imgui.ImGuiContext = undefined,
        allocator: *std.mem.Allocator = undefined,
        output: *internal.DebugOutputWindow = undefined,
        frame_timings_window: *internal.FrameTimingsWindow = undefined,
        memory_usage_window: *internal.MemoryUsageWindow = undefined,
    } else extern struct {};
};

/// Type that signifies a pointer to your game state, you will need to cast it to the type you are using for your game
/// state.
/// ## Example if you struct is called State:
/// ```
/// const state: *State = @ptrCast(@alignCast(state_ptr));
/// ```
pub const GameStatePtr = *anyopaque;

/// The struct that is passed to the `tick` function, all fields are in seconds. Most use cases should rely on the
/// scaled times, the unscaled times are relevant when your game uses scaled time (slow motion or fast forward) but
/// still wants to keep track of how much time has actually passed.
pub const Time = extern struct {
    time: f64 = 0,
    delta_time: f64 = 0,
    unscaled_time: f64 = 0,
    unscaled_delta_time: f64 = 0,

    /// The time scale used to calculate `time` and `delta_time`, exposed to allow the game to control the rate at
    /// which time passes. Changes take effect on the next frame. Flint applies no clamping, negative values will
    /// cause `time` to decrease and `delta_time` to be negative. The game should restrict this value based on the
    /// requirements of the game logic works.
    time_scale: *f64,
};

/// Called before the game has been initialized. The settings returned will decide what type of init dependencies will
/// be passed.
getSettings: *const fn () callconv(.c) Settings = undefined,

/// Called when the game starts, used to setup your game state and return a pointer to it which will be held by the main
/// executable and passed to all subsequent calls into the game. Includes a minimal set of dependencies.
initMinimal: ?*const fn (Dependencies.Minimal) callconv(.c) GameStatePtr = null,
/// Called when the game starts, used to setup your game state and return a pointer to it which will be held by the main
/// executable and passed to all subsequent calls into the game. Includes a full set of dependencies for 2D games.
initFull2D: ?*const fn (Dependencies.Full2D) callconv(.c) GameStatePtr = null,
/// Called when the game starts, used to setup your game state and return a pointer to it which will be held by the main
/// executable and passed to all subsequent calls into the game. Includes a full set of dependencies for 3D games.
initFull3D: ?*const fn (Dependencies.Full3D) callconv(.c) GameStatePtr = null,

/// Called just before the game exits.
deinit: *const fn (GameStatePtr) callconv(.c) void = undefined,

/// Called just before a code/asset hot reload. Use it for any clean up needed to support hot reloading,
/// like unloading your assets.
willReload: *const fn (GameStatePtr) callconv(.c) void = undefined,
/// Called after a code/asset hot reload. Use it to load your assets again.
reloaded: *const fn (GameStatePtr, ?*imgui.ImGuiContext) callconv(.c) void = undefined,

/// Called on every frame, return false from it to exit the game.
processInput: *const fn (GameStatePtr) callconv(.c) bool = undefined,
/// Called on every frame, use this to update your game state based on how much time has passed.
tick: *const fn (GameStatePtr, time: Time) callconv(.c) void = undefined,
/// Called on every frame, use this to draw your game.
draw: *const fn (GameStatePtr) callconv(.c) void = undefined,

/// Returns the type of dependencies expected by the game based on which init function is defined.
pub fn getDependcyType(self: GameLib) !DependencySet {
    return if (self.initMinimal != null)
        .Minimal
    else if (self.initFull2D != null)
        .Full2D
    else if (self.initFull3D != null)
        .Full3D
    else
        return error.NoInitFound;
}

/// Loads the function pointers to the game library being loaded. This is used by Flint internally.
pub fn load(self: *GameLib, dyn_lib: *os.LoadedLibrary) !void {
    var init_function_found: bool = false;
    const self_info = @typeInfo(GameLib).@"struct";
    inline for (self_info.field_names, 0..) |lib_fn_name, i| {
        var fn_found: bool = false;

        switch (@typeInfo(self_info.field_types[i])) {
            .pointer => |ptr_info| {
                if (@typeInfo(ptr_info.child) == .@"fn") {
                    fn_found = try self.lookupFunction(dyn_lib, lib_fn_name, self_info.field_types[i]);
                }
            },
            .optional => |optional_info| {
                const ptr_info = @typeInfo(optional_info.child);
                if (ptr_info == .pointer) {
                    fn_found = try self.lookupFunction(dyn_lib, lib_fn_name, optional_info.child);
                }
            },
            else => {},
        }

        if (fn_found) {
            if (isInitFunction(lib_fn_name)) {
                if (init_function_found) {
                    std.log.err("Multiple init functions found in the game library, only one is allowed.", .{});
                    return error.MultipleInits;
                }

                init_function_found = true;
            }
        } else {
            if (!isInitFunction(lib_fn_name)) {
                std.log.err("Failed to locate the `{s}` function in the game library, it is required", .{lib_fn_name});
                return error.LookupFail;
            }
        }
    }

    if (!init_function_found) {
        std.log.err("Failed to locate any init functions in the game library, one is required.", .{});
        return error.LookupFail;
    }
}

fn isInitFunction(name: []const u8) bool {
    return std.mem.eql(u8, name, "initMinimal") or
        std.mem.eql(u8, name, "initFull2D") or
        std.mem.eql(u8, name, "initFull3D");
}

fn lookupFunction(
    self: *GameLib,
    dyn_lib: *os.LoadedLibrary,
    comptime name: [:0]const u8,
    comptime T: type,
) !bool {
    var fn_found: bool = false;

    if (os.lookupLibraryFunction(dyn_lib, name, T)) |function| {
        const fn_ptr = &@field(self, name);
        fn_ptr.* = @ptrCast(function);
        fn_found = true;
    }

    return fn_found;
}
