const std = @import("std");

/// Wired by the engine's `buildExamples` step.
pub const demo_name = "android";

/// Desktop builds a native executable; Android targets build the shared
/// library the SDLActivity host loads (libandroid.so).
pub fn build(b: *std.Build, options: anytype, mod: anytype, deps: anytype) ?*std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path("demos/android/src/main.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .strip = false,
        .imports = &.{
            .{ .name = "z", .module = mod },
        },
    });

    const is_android = options.target.result.abi == .android;
    if (!is_android) {
        return b.addExecutable(.{
            .name = demo_name,
            .root_module = module,
        });
    }

    // The engine's C dependencies (flecs, imgui) and this demo all need the
    // NDK sysroot and position-independent code on Android.
    const libc_file = androidLibCFile(b);
    for ([_]*std.Build.Step.Compile{ deps.flecs, deps.imgui }) |dependency| {
        dependency.setLibCFile(libc_file);
        dependency.root_module.pic = true;
    }

    const lib = b.addLibrary(.{
        .name = demo_name,
        .linkage = .dynamic,
        .root_module = module,
    });
    lib.setLibCFile(libc_file);

    // SDL3 comes from the committed AAR, extracted by android-stage into sdl3/lib.
    lib.root_module.addLibraryPath(b.path("demos/android/android/sdl3/lib"));
    lib.root_module.linkSystemLibrary("SDL3", .{
        .use_pkg_config = .no,
        .search_strategy = .no_fallback,
    });
    lib.root_module.linkLibrary(deps.flecs);
    lib.root_module.linkLibrary(deps.imgui);

    return lib;
}

fn androidLibCFile(b: *std.Build) std.Build.LazyPath {
    const ndk = b.graph.environ_map.get("ANDROID_NDK_ROOT") orelse
        @panic("ANDROID_NDK_ROOT is not set; build Android targets inside the devenv shell");
    const sysroot = b.pathJoin(&.{
        ndk,
        "toolchains/llvm/prebuilt/linux-x86_64/sysroot",
    });
    const libdir = b.pathJoin(&.{ sysroot, "usr/lib/aarch64-linux-android/26" });
    return b.addWriteFiles().add("android-libc.txt", b.fmt(
        "include_dir={s}/usr/include\n" ++
            "sys_include_dir={s}/usr/include/aarch64-linux-android\n" ++
            "cc_dir={s}\n" ++
            "crt_dir={s}\n" ++
            "msvc_lib_dir=\n" ++
            "kernel32_lib_dir=\n" ++
            "darwin_sdk_dir=\n",
        .{ sysroot, sysroot, libdir, libdir },
    ));
}
