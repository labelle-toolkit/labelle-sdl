//! "Does this project need SDL2?" — decided from the project's own
//! `project.labelle`, which the provider reads from the context's
//! `project_dir` (the contract passes no project fields, only the path).
//!
//! The rule:
//!
//!   needs SDL2  <=>  backend == sdl
//!                or (backend == bgfx and .gamepad != .none
//!                    and bgfx is not known to be >= 0.56.0)
//!
//! The `sdl` backend links SDL2 as its renderer. bgfx linked it for its
//! desktop gamepad source until 0.56.0, which moved gamepads to the
//! labelle-gamepad plugin (labelle-gamepad#1; the plugin loads SDL2 at run
//! time). The project picks this provider's version itself (`.plugins`),
//! apart from the bgfx it builds with, so a project on an older bgfx keeps
//! getting SDL2: bgfx counts as new only when `.backend_package.version`
//! says so. With no version, the assembler's pinned bgfx decides, which may
//! be old, so SDL2 is provided (at worst an unused SDL2.dll on Windows).
//!
//! The backend is `.backend` when given, else `.backend_package.name`, else
//! `bgfx` (the CLI's `default_backend`). Any other backend (wgpu, null, a
//! third-party package) is not known to need SDL2, so it gets nothing.
//!
//! Only these fields are read, from the ZON syntax tree, so an unknown
//! backend tag or any other field a newer schema adds never fails a hook.
const std = @import("std");

/// The CLI's `default_backend`: the backend of a project that declares none.
pub const default_backend = "bgfx";

/// The first bgfx release with no SDL2 gamepad source (labelle-bgfx#305).
pub const bgfx_without_sdl2: std.SemanticVersion = .{ .major = 0, .minor = 56, .patch = 0 };

pub const Fields = struct {
    /// `.backend = .<tag>`, as the tag name.
    backend: ?[]const u8 = null,
    /// `.backend_package = .{ .name = "<name>", ... }`.
    backend_package: ?[]const u8 = null,
    /// `.backend_package = .{ ..., .version = "<semver>" }`.
    backend_version: ?[]const u8 = null,
    /// `.gamepad = .<tag>` (`auto` or `none`), read by older bgfx only.
    gamepad: ?[]const u8 = null,

    /// The effective backend identity.
    pub fn backendName(f: Fields) []const u8 {
        return f.backend orelse f.backend_package orelse default_backend;
    }

    /// The SDL `render` backend: needs the headers and SDL2_mixer too.
    pub fn sdlRenderer(f: Fields) bool {
        return std.mem.eql(u8, f.backendName(), "sdl");
    }

    /// A bgfx that may still link SDL2 for its gamepad source.
    pub fn bgfxGamepadSdl2(f: Fields) bool {
        if (!std.mem.eql(u8, f.backendName(), "bgfx")) return false;
        if (f.gamepad) |g| if (std.mem.eql(u8, g, "none")) return false;
        const text = f.backend_version orelse return true;
        const v = std.SemanticVersion.parse(text) catch return true;
        return v.order(bgfx_without_sdl2) == .lt;
    }

    pub fn needsSdl2(f: Fields) bool {
        return f.sdlRenderer() or f.bgfxGamepadSdl2();
    }
};

pub const Error = error{ProjectFileInvalid} || std.mem.Allocator.Error;

/// Read the fields the rule needs out of `project.labelle` source. Arena-allocated
/// (the strings are copies). A file that does not parse is refused: the
/// CLI and assembler would refuse it too, and guessing could download SDL2
/// for nothing or skip it when needed.
pub fn parseFields(a: std.mem.Allocator, source: [:0]const u8) Error!Fields {
    var ast = try std.zig.Ast.parse(a, source, .{ .mode = .zon });
    defer ast.deinit(a);
    if (ast.errors.len != 0) return error.ProjectFileInvalid;
    const zoir = try std.zig.ZonGen.generate(a, ast, .{});
    defer zoir.deinit(a);
    if (zoir.hasCompileErrors()) return error.ProjectFileInvalid;
    const root = std.zig.Zoir.Node.Index.root.get(&zoir);
    const top = switch (root) {
        .struct_literal => |s| s,
        .empty_literal => return .{},
        else => return error.ProjectFileInvalid,
    };
    var out: Fields = .{};
    for (top.names, 0..) |name_nts, i| {
        const name = name_nts.get(&zoir);
        const value = top.vals.at(@intCast(i)).get(&zoir);
        if (std.mem.eql(u8, name, "backend")) {
            out.backend = try enumTag(a, &zoir, value);
        } else if (std.mem.eql(u8, name, "gamepad")) {
            out.gamepad = try enumTag(a, &zoir, value);
        } else if (std.mem.eql(u8, name, "backend_package")) {
            const pkg = switch (value) {
                .struct_literal => |s| s,
                .null => continue,
                else => return error.ProjectFileInvalid,
            };
            for (pkg.names, 0..) |pkg_name, j| {
                const field = pkg_name.get(&zoir);
                const val = pkg.vals.at(@intCast(j)).get(&zoir);
                if (std.mem.eql(u8, field, "name")) {
                    switch (val) {
                        .string_literal => |s| out.backend_package = try a.dupe(u8, s),
                        else => return error.ProjectFileInvalid,
                    }
                } else if (std.mem.eql(u8, field, "version")) {
                    // Not a string: treated as unknown (an older bgfx).
                    switch (val) {
                        .string_literal => |s| out.backend_version = try a.dupe(u8, s),
                        else => {},
                    }
                }
            }
        }
    }
    return out;
}

fn enumTag(a: std.mem.Allocator, zoir: *const std.zig.Zoir, value: std.zig.Zoir.Node) Error![]const u8 {
    return switch (value) {
        .enum_literal => |tag| try a.dupe(u8, tag.get(zoir)),
        else => error.ProjectFileInvalid,
    };
}

/// `<project_dir>/project.labelle`'s fields.
pub fn load(a: std.mem.Allocator, io: std.Io, project_dir: []const u8) !Fields {
    const path = try std.fs.path.join(a, &.{ project_dir, "project.labelle" });
    const bytes = try std.Io.Dir.cwd().readFileAllocOptions(io, path, a, .limited(4 * 1024 * 1024), .of(u8), 0);
    return parseFields(a, bytes);
}

// ── Tests ─────────────────────────────────────────────────────────────────

fn needs(source: [:0]const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    return (try parseFields(arena.allocator(), source)).needsSdl2();
}

test "sdl always; bgfx before 0.56.0 unless .gamepad = .none" {
    try std.testing.expect(try needs(".{ .name = \"g\", .backend = .sdl }"));
    try std.testing.expect(try needs(".{ .name = \"g\", .backend = .sdl, .gamepad = .none }"));
    for ([_][:0]const u8{
        // No version: the assembler's pinned bgfx may be an older one.
        ".{ .name = \"g\", .backend = .bgfx }",
        ".{ .name = \"g\", .backend = .bgfx, .gamepad = .auto }",
        ".{ .name = \"g\", .backend = .bgfx, .backend_package = .{ .name = \"bgfx\", .repo = \"x\", .version = \"0.55.3\" } }",
        // An unreadable version is treated as an older bgfx.
        ".{ .name = \"g\", .backend = .bgfx, .backend_package = .{ .name = \"bgfx\", .repo = \"x\", .version = \"latest\" } }",
    }) |src| try std.testing.expect(try needs(src));
    for ([_][:0]const u8{
        ".{ .name = \"g\", .backend = .bgfx, .gamepad = .none }",
        // bgfx 0.56.0 moved gamepads to the labelle-gamepad plugin
        // (labelle-gamepad#1): no SDL2, whatever `.gamepad` says.
        ".{ .name = \"g\", .backend = .bgfx, .backend_package = .{ .name = \"bgfx\", .repo = \"x\", .version = \"0.56.0\" } }",
        ".{ .name = \"g\", .backend = .bgfx, .gamepad = .auto, .backend_package = .{ .name = \"bgfx\", .repo = \"x\", .version = \"1.2.0\" } }",
        ".{ .name = \"g\", .backend = .sokol }",
        ".{ .name = \"g\", .backend = .raylib }",
        ".{ .name = \"g\", .backend = .wgpu }",
        ".{ .name = \"g\", .backend = .null }",
    }) |src| try std.testing.expect(!try needs(src));
}

test "no .backend: the backend package's name, else the default bgfx" {
    // Nothing declared: bgfx with the default gamepad, so SDL2 is needed.
    try std.testing.expect(try needs(".{ .name = \"g\" }"));
    try std.testing.expect(!try needs(".{ .name = \"g\", .gamepad = .none }"));
    // The package name decides when there is no enum.
    try std.testing.expect(try needs(".{ .name = \"g\", .backend_package = .{ .name = \"sdl\", .repo = \"github.com/labelle-toolkit/labelle-sdl\", .version = \"0.3.2\" }, .gamepad = .none }"));
    // A third-party backend is not known to link SDL2.
    try std.testing.expect(!try needs(".{ .name = \"g\", .backend_package = .{ .name = \"acme\", .repo = \"local:../acme\" } }"));
    // `.backend` wins over the package name, as in the CLI.
    try std.testing.expect(!try needs(".{ .name = \"g\", .backend = .wgpu, .backend_package = .{ .name = \"sdl\", .repo = \"x\" } }"));
}

test "a real project.labelle shape parses: comments, nested plugins, unknown fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const f = try parseFields(arena.allocator(),
        \\.{
        \\    .name = "flying_platform",
        \\    // a comment
        \\    .backend = .bgfx,
        \\    .window = .{ .width = 1280, .height = 720, .title = "FP" },
        \\    .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.25.0" },
        \\    .gamepad = .none,
        \\    .plugins = .{
        \\        .{ .name = "sdl2", .repo = "github.com/labelle-toolkit/labelle-sdl", .version = "0.4.0" },
        \\    },
        \\    .future_field = .{ 1, 2.5, 'c', null, true },
        \\}
    );
    try std.testing.expectEqualStrings("bgfx", f.backend.?);
    try std.testing.expectEqualStrings("bgfx", f.backend_package.?);
    try std.testing.expectEqualStrings("0.25.0", f.backend_version.?);
    try std.testing.expectEqualStrings("none", f.gamepad.?);
    try std.testing.expect(!f.needsSdl2());
    try std.testing.expect(!f.sdlRenderer());
}

test "a malformed project.labelle is refused, not guessed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.ProjectFileInvalid, parseFields(a, ".{ .backend = "));
    try std.testing.expectError(error.ProjectFileInvalid, parseFields(a, ".{ .backend = \"sdl\" }"));
    try std.testing.expectError(error.ProjectFileInvalid, parseFields(a, ".{ .backend_package = .sdl }"));
    try std.testing.expectError(error.ProjectFileInvalid, parseFields(a, "42"));
    _ = try parseFields(a, ".{}");
}

test "load reads project_dir/project.labelle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "project.labelle", .data = ".{ .name = \"g\", .backend = .bgfx }" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const f = try load(a, io, dir);
    try std.testing.expectEqualStrings("bgfx", f.backendName());
    try std.testing.expect(f.needsSdl2());
}
