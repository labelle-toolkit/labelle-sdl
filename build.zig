const std = @import("std");
const builtin = @import("builtin");
const helpers = @import("build_helpers.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ── The `sdl2` provider (plugin.labelle, RFC labelle-cli#471 S1) ─────
    // Declared FIRST and dependency-free: the CLI builds it with
    // `zig build install-provider --system <zig-cache>/p`, which never
    // fetches, so nothing below may be required to reach these steps.
    //
    // `labelle_sdl2` is the module the assembler imports for a `.plugins`
    // entry named `sdl2` (`labelle_<name>`); it is empty.
    _ = b.addModule("labelle_sdl2", .{
        .root_source_file = b.path("src/sdl2_provider.zig"),
        .target = target,
        .optimize = optimize,
    });
    // `bin/labelle-sdl2`, the one executable every command/hook names.
    // Always built for the host, whatever `-Dtarget` says; std only.
    const provider_module = b.createModule(.{
        .root_source_file = b.path("tools/main.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    // `tools/main.zig`'s test checks its routing table against the manifest.
    provider_module.addAnonymousImport("plugin.labelle", .{ .root_source_file = b.path("plugin.labelle") });
    const provider = b.addExecutable(.{ .name = "labelle-sdl2", .root_module = provider_module });
    b.step("install-provider", "Install the labelle-cli sdl2 provider tool (bin/labelle-sdl2)")
        .dependOn(&b.addInstallArtifact(provider, .{}).step);
    const provider_tests = b.addRunArtifact(b.addTest(.{ .root_module = provider_module }));
    b.step("test-provider", "Run the sdl2 provider host-tool tests (wire contract, needs-SDL2, cache, staging, doctor)")
        .dependOn(&provider_tests.step);
    const test_step = b.step("test", "Run SDL backend build-helper tests and the provider tests");
    test_step.dependOn(&provider_tests.step);

    // labelle-core — frozen gamepad event contract types consumed by the
    // input backend (GamepadEvent / GamepadDescription, core#18). Lazy, so
    // the provider build above never needs it: under `--system` an absent
    // package is skipped rather than requested (a request fails the whole
    // `--system` build). A normal build that lacks it gets null on the
    // first configure pass and is re-run once zig fetched it, so the modules
    // below are still declared (a consumer's `.module("gfx")` must resolve)
    // and only the core-importing wiring waits for it.
    const core_mod: ?*std.Build.Module = blk: {
        if (b.graph.system_package_mode and !lazyDepFetched(b, "labelle_core")) break :blk null;
        const dep = b.dependencyLazy("labelle_core", .{ .target = target, .optimize = optimize }) catch break :blk null;
        break :blk dep.module("labelle-core");
    };

    // SDL2 install prefix. On Linux and Windows, SDL2 headers and
    // libraries live in system-wide paths that Zig finds automatically;
    // no prefix is needed. On macOS, SDL2 is typically installed via
    // Homebrew under /opt/homebrew (Apple Silicon) or /usr/local
    // (Intel), and Zig doesn't search those by default.
    //
    // Override via `-Dsdl-prefix=/custom/path` for non-standard installs
    // or cross-compilation (auto-detect skips cross-compile — see
    // build_helpers.zig for the logic and test cases).
    //
    // Zig 0.17 caches the configure result, keyed on the `-D` options and
    // the target but not on the host filesystem or the environment. The
    // Homebrew probe (`HostProbe.dirExists`) and the `LABELLE_SDL2_LIB` read
    // below therefore poison the configure cache when they run, so build()
    // runs on every `zig build` as it did on 0.16. A probe cannot be
    // declared as a configure input instead: that fails the configure when
    // the path does not exist. Builds that do neither (Linux, cross-compiles,
    // an explicit `-Dsdl-prefix` off Windows) stay cached.
    HostProbe.graph = b.graph;
    const sdl_prefix: []const u8 = b.option(
        []const u8,
        "sdl-prefix",
        "SDL2 install prefix (auto-detected on macOS Homebrew; on Windows set LABELLE_SDL2_LIB instead)",
    ) orelse helpers.detectSdlPrefix(target.result.os.tag, builtin.target.os.tag, HostProbe.dirExists);

    // Windows: honour `LABELLE_SDL2_LIB` (the dir holding `libSDL2.dll.a`,
    // e.g. the SDL2 MinGW devel package's `x86_64-w64-mingw32/lib` that
    // `labelle` provisions) — same contract as labelle-bgfx.
    // Its sibling `include` dir is added too, for the SDL bindings. Applied
    // on top of `-Dsdl-prefix`; ignored off Windows and when cross-compiling,
    // to another OS or to another CPU architecture (where the variable is
    // not even read, see the cache note above).
    const target_platform = helpers.Platform.of(target.result);
    const host_platform = helpers.Platform.of(builtin.target);
    const env_sdl2_lib: ?[]const u8 = if (helpers.honoursEnv(target_platform, host_platform)) env: {
        b.graph.poisonCache();
        break :env b.graph.environ_map.get("LABELLE_SDL2_LIB");
    } else null;
    const env_paths = helpers.envSdlPaths(
        b.allocator,
        target_platform,
        host_platform,
        env_sdl2_lib,
    ) catch @panic("OOM");
    const sdl_paths: SdlPaths = .{
        .prefix = sdl_prefix,
        .env = env_paths,
        .windows = target.result.os.tag == .windows,
    };

    // Shared SDL2 bindings module — ensures a single set of opaque types.
    // Only include/library *paths* are set here (the include paths for the C
    // translation of the SDL headers, see `addSdlBindings`).
    // Actual linkSystemLibrary calls are deferred to the final executable
    // to prevent duplicate dylib entries when multiple modules import sdl.
    const sdl_mod = b.addModule("sdl", .{
        .root_source_file = b.path("src/sdl.zig"),
        .target = target,
        .optimize = optimize,
    });
    addSdlPaths(b, sdl_mod, sdl_paths);
    addSdlBindings(b, sdl_mod, "sdl_c", b.path("src/sdl_c.h"), target, optimize, sdl_paths);

    // ── Gfx backend module ──────────────────────────────────────────
    const gfx_mod = b.addModule("gfx", .{
        .root_source_file = b.path("src/gfx.zig"),
        .target = target,
        .optimize = optimize,
    });
    gfx_mod.addImport("sdl", sdl_mod);

    // ── Input backend module ────────────────────────────────────────
    const input_mod = b.addModule("input", .{
        .root_source_file = b.path("src/input.zig"),
        .target = target,
        .optimize = optimize,
    });
    input_mod.addImport("sdl", sdl_mod);
    if (core_mod) |core| input_mod.addImport("labelle_core", core);

    // ── Audio backend module ────────────────────────────────────────
    // audio.zig has its own bindings (SDL + SDL_mixer in one translation,
    // `sdl_mixer_c`), so it needs the paths directly.
    const audio_mod = b.addModule("audio", .{
        .root_source_file = b.path("src/audio.zig"),
        .target = target,
        .optimize = optimize,
    });
    audio_mod.addImport("sdl", sdl_mod);
    addSdlPaths(b, audio_mod, sdl_paths);
    addSdlBindings(b, audio_mod, "sdl_mixer_c", b.path("src/sdl_mixer_c.h"), target, optimize, sdl_paths);
    // audio.zig calls Mix_* directly, so the module links SDL2_mixer itself,
    // the same way window_mod links SDL2 below: the link reaches the
    // consumer exe through the import. The generated build.zig links nothing
    // for this backend (link.txt is empty), so without this every game that
    // uses audio failed with `undefined symbol: Mix_FreeChunk` (#16). Only
    // this module uses SDL_mixer, so there is no duplicate entry.
    //
    // pkg-config only on the system search (Linux): where addSdlPaths
    // supplies the lib dir (macOS Homebrew, `-Dsdl-prefix`, LABELLE_SDL2_LIB)
    // it links by name, because Homebrew's SDL2_mixer.pc does not resolve
    // without an extra PKG_CONFIG_PATH (#31, see `mixerUsesPkgConfig`).
    audio_mod.linkSystemLibrary("SDL2_mixer", .{
        .use_pkg_config = if (helpers.mixerUsesPkgConfig(sdl_paths.prefix, sdl_paths.env)) .yes else .no,
    });

    // ── Window backend module ───────────────────────────────────────
    const window_mod = b.addModule("window", .{
        .root_source_file = b.path("src/window.zig"),
        .target = target,
        .optimize = optimize,
    });
    window_mod.addImport("sdl", sdl_mod);
    window_mod.addImport("gfx", gfx_mod);
    window_mod.addImport("input", input_mod);
    window_mod.addImport("audio", audio_mod);

    // ── Unit tests for build_helpers.zig ────────────────────────────
    const helper_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("build_helpers.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(helper_tests).step);

    // The tests below import labelle-core (see `core_mod`). Without it in
    // `--system` mode `test` must not pass having skipped them: it fails,
    // naming the package. (`install-provider` / `test-provider` stay
    // usable.) Outside `--system` a null here is the first configure pass;
    // zig fetches the package and re-runs the build script.
    const core = core_mod orelse {
        if (b.graph.system_package_mode) test_step.dependOn(&b.addFail(
            "labelle_core is not in the --system package directory: the input, window and " ++
                "contract tests cannot run (fetch it, or run `zig build test-provider` for the provider tests only)",
        ).step);
        return;
    };
    // They also compile the SDL bindings (see `addSdlBindings`): same rule.
    if (b.graph.system_package_mode and !lazyDepFetched(b, "translate_c")) {
        test_step.dependOn(&b.addFail(
            "translate_c is not in the --system package directory: the input, window and " ++
                "contract tests cannot run (fetch it, or run `zig build test-provider` for the provider tests only)",
        ).step);
        return;
    }

    // ── Input backend unit tests (gamepad mapping/ring logic) ───────
    // Imports the same sdl + labelle-core modules and links SDL2 so the
    // SDL_CONTROLLER_* constants resolve. These tests are hardware-free.
    const input_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/input.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "sdl", .module = sdl_mod },
                .{ .name = "labelle_core", .module = core },
            },
        }),
    });
    addSdlPaths(b, input_tests.root_module, sdl_paths);
    input_tests.root_module.linkSystemLibrary("SDL2", .{});
    test_step.dependOn(&b.addRunArtifact(input_tests).step);

    // ── Compile-check window.zig ────────────────────────────────────
    // window.zig owns the SDL window lifecycle, including the
    // fullscreen toggle (SDL_SetWindowFullscreen / SDL_GetWindowFlags).
    // Forcing a test binary off window_mod pulls the full module graph
    // (sdl + gfx + input + audio) into the build so any breakage in the
    // SDL-bindings-backed fullscreen path is caught at `zig build test`.
    // Depend on the compile step (not a run step) so it also works under
    // cross-compilation where the host can't execute the binary; the SDL
    // lib path is needed to link SDL2.
    const window_tests = b.addTest(.{ .root_module = window_mod });
    addSdlPaths(b, window_mod, sdl_paths);
    window_mod.linkSystemLibrary("SDL2", .{});
    test_step.dependOn(&window_tests.step);

    // ── Audio link check (#16) ──────────────────────────────────────
    // Builds a test binary that imports ONLY the audio module and links
    // SDL2 by hand, exactly like a generated game, whose SDL2 comes from
    // window_mod and which links nothing else. It references the Mix_*
    // callers, so it fails to link if audio_mod stops carrying SDL2_mixer.
    // It is run, not just compiled: a compile step whose binary nothing uses
    // is only type-checked, and the missing symbols only show at link time.
    const audio_link_mod = b.createModule(.{
        .root_source_file = b.path("src/audio_link_check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "audio", .module = audio_mod }},
    });
    addSdlPaths(b, audio_link_mod, sdl_paths);
    audio_link_mod.linkSystemLibrary("SDL2", .{});
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = audio_link_mod })).step);

    // ── labelle-core contract conformance self-check (#502) ─────────
    // Test-only module that imports labelle-core and compile-proves this
    // backend satisfies assertWindow/assertInput/assertBackend — the same
    // gates the assembler emits into every generated main.zig. The shipped
    // src/window.zig deliberately does NOT import labelle-core, so the module
    // graph consumed by generated games stays untouched. Mirrors input_tests'
    // SDL2 wiring so the behavioral runWindowSuite RUNS host-side.
    const contract_check_mod = b.createModule(.{
        .root_source_file = b.path("src/contract_check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "labelle_core", .module = core },
            .{ .name = "window", .module = window_mod },
            .{ .name = "input", .module = input_mod },
            .{ .name = "gfx", .module = gfx_mod },
        },
    });
    addSdlPaths(b, contract_check_mod, sdl_paths);
    contract_check_mod.linkSystemLibrary("SDL2", .{});
    const contract_check = b.addTest(.{ .root_module = contract_check_mod });
    test_step.dependOn(&b.addRunArtifact(contract_check).step);
}

const SdlPaths = struct {
    /// `-Dsdl-prefix` / auto-detected Homebrew prefix ("" = system search).
    prefix: []const u8,
    /// From `LABELLE_SDL2_LIB` (Windows host + target of the same arch only).
    env: ?helpers.EnvSdlPaths,
    /// Windows target: the SDL headers pull in C runtime headers
    /// (`process.h`, ...) that Zig only exposes when the module links libc.
    windows: bool,
};

fn addSdlPaths(b: *std.Build, mod: *std.Build.Module, paths: SdlPaths) void {
    if (paths.windows) mod.link_libc = true;
    if (paths.prefix.len != 0) {
        mod.addIncludePath(b.graph.cwdRelativePath(b.pathJoin(&.{ paths.prefix, "include" })));
        mod.addLibraryPath(b.graph.cwdRelativePath(b.pathJoin(&.{ paths.prefix, "lib" })));
    }
    if (paths.env) |e| {
        if (e.include) |inc| mod.addIncludePath(b.graph.cwdRelativePath(inc));
        mod.addLibraryPath(b.graph.cwdRelativePath(e.lib));
    }
}

/// Zig bindings for the SDL headers in `header`, wired onto `mod` as the
/// import `import_name`. This is what `@cImport` did inside the Zig source
/// before Zig 0.17 removed it; the source now does `@import(import_name)`,
/// and the header is translated by the build with the `translate_c` package.
///
/// `@cImport` took its include paths from the module that contained it. A
/// translate-c run does not, so the SDL include dirs are repeated here (on
/// a native Linux build translate-c finds `/usr/include` itself, like Zig).
///
/// `translate_c` is a lazy dependency, for the same reason labelle-core is:
/// the provider build (`--system`, no fetching) must not need it. When it is
/// not there yet, `mod` is left without the import. That is the `--system`
/// provider build, which compiles none of these modules, or the first
/// configure pass of a normal build, which zig re-runs once it fetched it.
fn addSdlBindings(
    b: *std.Build,
    mod: *std.Build.Module,
    import_name: []const u8,
    header: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    paths: SdlPaths,
) void {
    if (b.graph.system_package_mode and !lazyDepFetched(b, "translate_c")) return;
    const translate_c = b.lazyImport(@This(), "translate_c") orelse return;
    const dep = b.dependencyLazy("translate_c", .{}) catch return;
    const t: translate_c.Translator = .init(dep, .{
        .name = import_name,
        .c_source_file = header,
        .target = target,
        .optimize = optimize,
    });
    if (paths.prefix.len != 0) t.addIncludePath(b.graph.cwdRelativePath(b.pathJoin(&.{ paths.prefix, "include" })));
    if (paths.env) |e| {
        if (e.include) |inc| t.addIncludePath(b.graph.cwdRelativePath(inc));
    }
    mod.addImport(import_name, t.mod);
}

/// Whether the lazy dependency `name` is already on disk, without marking
/// it needed (which `b.dependencyLazy` does, and which fails a `--system`
/// build). The same availability test `std.Build.dependencyLazy` makes.
fn lazyDepFetched(b: *std.Build, name: []const u8) bool {
    const hash = for (b.available_deps) |dep| {
        if (std.mem.eql(u8, dep[0], name)) break dep[1];
    } else return false;
    const entry = std.Build.package_map.get(hash) orelse return false;
    return entry.available;
}

/// The host filesystem probe behind `helpers.detectSdlPrefix`. Every probe
/// poisons the configure cache (see the note at the `sdl-prefix` option).
const HostProbe = struct {
    var graph: ?*std.Build.Graph = null;

    fn dirExists(path: []const u8) bool {
        const g = graph orelse @panic("HostProbe.graph is not set");
        g.poisonCache();
        if (std.fs.path.isAbsolute(path)) {
            std.Io.Dir.accessAbsolute(g.io, path, .{}) catch return false;
        } else {
            std.Io.Dir.cwd().access(g.io, path, .{}) catch return false;
        }
        return true;
    }
};
