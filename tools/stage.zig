//! The `stage` hook (after build, desktop): copy the runtime `SDL2.dll`
//! (and, for the `sdl` render backend, `SDL2_mixer.dll`) next to the
//! freshly built game exe, ported from labelle-cli `stageSdl2DllBesideExe`
//! (cli#285).
//!
//! The Windows loader resolves a process's implicitly linked DLLs from the
//! exe's own directory first. The build installs the exe into
//! `<target_dir>/zig-out/bin/` but nothing puts the DLLs there, so the
//! launch fails with a bare `FileNotFound`. PATH (the env hook's
//! `path_prepend`) is consulted only after the exe's directory, never
//! reaches the game the core `labelle run` launches, and a user-provided
//! `LABELLE_SDL2_LIB` is not on PATH at all; a copy beside the exe covers
//! every launch.
//!
//! The DLLs are looked up where the build linked from: the hook inherits
//! the build's merged environment (contract §2 "Scope"), so its
//! `LABELLE_SDL2_LIB` is the env hook's contribution or the user's value.
//! A staged copy is replaced whenever it differs from that source (a
//! switched SDL2 install, a new pin), so the exe never runs a stale DLL.
const std = @import("std");
const sdl2 = @import("sdl2.zig");

/// The SDL2_mixer runtime the `sdl` backend's audio links. Not provisioned:
/// it comes with the user's `LABELLE_SDL2_LIB` package. Only this one DLL
/// is staged: the official SDL2_mixer MinGW package (2.8.0, the one the CI
/// uses) ships `SDL2_mixer.dll` alone in `bin/`, its codecs built in, and
/// copying "every DLL beside it" would sweep a whole MSYS2 `bin/`.
pub const mixer_dll_name = "SDL2_mixer.dll";

/// Locate the runtime DLL `name`, mirroring the linker's own resolution:
///   1. `<lib>/<name>`         (the provisioner puts SDL2.dll in lib/)
///   2. `<lib>/../bin/<name>`  (the upstream MinGW package layout)
///   3. the provider cache's lib dir (`cache_lib`), only when no `<lib>`
///      is active
/// where `<lib>` is `LABELLE_SDL2_LIB` as the build saw it. With a `<lib>`
/// the exe linked that package's import lib, so a cached DLL of another
/// SDL2 release must not stand in for it: none found there is null (the
/// runtime then comes from PATH).
pub fn locateDll(a: std.mem.Allocator, io: std.Io, name: []const u8, lib_dir: ?[]const u8, cache_lib: ?[]const u8) ?[]const u8 {
    if (lib_dir) |lib| if (lib.len > 0) {
        const in_lib = std.fs.path.join(a, &.{ lib, name }) catch return null;
        if (sdl2.exists(io, in_lib)) return in_lib;
        const in_bin = std.fs.path.join(a, &.{ lib, "..", "bin", name }) catch return null;
        if (sdl2.exists(io, in_bin)) return in_bin;
        return null;
    };
    if (cache_lib) |lib| {
        const p = std.fs.path.join(a, &.{ lib, name }) catch return null;
        if (sdl2.exists(io, p)) return p;
    }
    return null;
}

pub const Outcome = union(enum) {
    /// Copied (new or replaced) from this source.
    staged: []const u8,
    /// The DLL beside the exe already equals the source.
    up_to_date,
    /// No `<target_dir>/zig-out/bin` (nothing was installed there).
    no_bin_dir,
    /// The DLL could not be located (nothing of ours is left beside the exe).
    not_found,
    /// The DLL could not be located, and the copy this provider staged by an
    /// earlier build was removed so it cannot shadow PATH.
    removed_stale,
    /// The DLL beside the exe is not the one this provider staged (the user
    /// put or replaced it): left alone.
    user_owned,
    /// The DLL beside the exe exists but could not be read (hashed): left
    /// alone, since its content is unknown.
    unreadable,
};

/// `<bin>/.<name>.labelle-sdl2`: written beside every DLL this provider
/// stages, recording the staged content (`<size> <sha256>`), so a later
/// build replaces or removes only a copy that is still exactly what it
/// staged — never a DLL the user put there or replaced.
fn markerPath(a: std.mem.Allocator, bin_dir: []const u8, name: []const u8) ![]const u8 {
    const file = try a.print(".{s}.labelle-sdl2", .{name});
    return std.fs.path.join(a, &.{ bin_dir, file });
}

/// DLLs are a few MB; this is ample headroom.
const max_dll_bytes = 256 * 1024 * 1024;

/// The identity of `path` (`<size> <sha256>`), or null when it can't be read.
fn digestOf(a: std.mem.Allocator, io: std.Io, path: []const u8) ?[]const u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_dll_bytes)) catch return null;
    defer a.free(bytes);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return a.print("{d} {s}", .{ bytes.len, &std.fmt.bytesToHex(sum, .lower) }) catch null;
}

/// What the marker says was staged, or null (absent, or an older format).
fn recorded(a: std.mem.Allocator, io: std.Io, marker: []const u8) ?[]const u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, marker, a, .limited(256)) catch return null;
    return std.mem.trim(u8, bytes, " \t\r\n");
}

fn eqlOpt(x: ?[]const u8, y: ?[]const u8) bool {
    return x != null and y != null and std.mem.eql(u8, x.?, y.?);
}

/// Stage the DLL `name` into `bin_dir`. A destination is only ever
/// replaced or removed while it still matches what the marker recorded;
/// otherwise it is the user's and stays. Copies are atomic (`copyFile`
/// renames a complete temporary file over it). A copy that fails after the
/// DLL was located is an error: the exe beside it would not start.
pub fn stageDll(a: std.mem.Allocator, io: std.Io, bin_dir: []const u8, name: []const u8, lib_dir: ?[]const u8, cache_lib: ?[]const u8) !Outcome {
    if (!sdl2.exists(io, bin_dir)) return .no_bin_dir;
    const dst = try std.fs.path.join(a, &.{ bin_dir, name });
    const marker = try markerPath(a, bin_dir, name);
    const cwd = std.Io.Dir.cwd();
    const staged = recorded(a, io, marker);
    const present = sdl2.exists(io, dst);
    const current = if (present) digestOf(a, io, dst) else null;
    // Present but unreadable: its content is unknown, so never touch it.
    if (present and current == null) {
        std.debug.print("labelle-sdl2: warning: could not read {s}; left as is\n", .{dst});
        return .unreadable;
    }
    const ours = eqlOpt(staged, current);
    // A marker that no longer describes the destination (replaced, or the
    // DLL gone) proves nothing any more: drop it, whatever happens next.
    // Fail closed: a stale marker left behind could later claim a user DLL
    // that happens to match its digest.
    if (staged != null and !ours) try dropMarker(io, marker);
    const src = locateDll(a, io, name, lib_dir, cache_lib) orelse {
        if (!present) return .not_found;
        if (!ours) return if (staged != null) .user_owned else .not_found;
        if (changedSince(a, io, dst, current)) return .user_owned;
        cwd.deleteFile(io, dst) catch |err| {
            std.debug.print("labelle-sdl2: could not remove the stale {s}: {s}\n", .{ dst, @errorName(err) });
            return error.Sdl2StageFailed;
        };
        try dropMarker(io, marker);
        return .removed_stale;
    };
    const wanted = digestOf(a, io, src) orelse return error.Sdl2StageFailed;
    // Equal to the source: nothing to do. An unmarked identical copy is
    // the user's and stays unmarked (it is never claimed).
    if (eqlOpt(current, wanted)) return .up_to_date;
    if (present and !ours) return .user_owned;
    if (present and changedSince(a, io, dst, current)) return .user_owned;
    // Replacing our own earlier copy: keep it aside until the new copy and
    // its marker are both committed, and put it back if either fails (its
    // marker is untouched until then, so the pair stays consistent). The
    // backup path is fresh for this run, so a file already there (a user's,
    // or an earlier run's leftover) is never deleted or overwritten (#14).
    const backup = if (present) try freshBackupPath(a, io, dst) else "";
    if (present) {
        cwd.rename(dst, cwd, backup, io) catch |err| {
            std.debug.print("labelle-sdl2: could not set {s} aside to replace it: {s}\n", .{ dst, @errorName(err) });
            return error.Sdl2StageFailed;
        };
    }
    cwd.copyFile(src, cwd, dst, io, .{}) catch |err| {
        std.debug.print("labelle-sdl2: found {s} but could not copy it to {s}: {s}\n", .{ src, dst, @errorName(err) });
        restore(io, present, backup, dst);
        return error.Sdl2StageFailed;
    };
    // Record what was actually published (the source may have changed
    // since it was hashed), and never leave a published DLL unmarked: it
    // would read as the user's from then on.
    const published = digestOf(a, io, dst);
    if (published == null or writeMarker(io, marker, published.?)) {
        restore(io, present, backup, dst);
        std.debug.print("labelle-sdl2: could not record the staged {s}; {s}\n", .{ dst, if (present) "kept the previous one" else "removed it" });
        return error.Sdl2StageFailed;
    }
    // The name is fresh every run, so a backup left here is never reclaimed
    // by a later build: say where it is (e.g. Windows refuses to delete a
    // DLL the running game still has loaded).
    if (present) cwd.deleteFile(io, backup) catch |err| {
        std.debug.print("labelle-sdl2: staged {s} but could not remove the previous copy at {s} ({s}); delete it by hand\n", .{ dst, backup, @errorName(err) });
    };
    return .{ .staged = src };
}

/// `<dst>.labelle-sdl2-old-<16 hex>`, a path nothing exists at: the only
/// backup `stageDll` ever deletes is one it made in the same run.
fn freshBackupPath(a: std.mem.Allocator, io: std.Io, dst: []const u8) ![]const u8 {
    var attempts: usize = 0;
    while (attempts < 8) : (attempts += 1) {
        var rnd: [8]u8 = undefined;
        randomSuffix(io, &rnd);
        const p = try a.print("{s}.labelle-sdl2-old-{x}", .{ dst, &rnd });
        if (!sdl2.exists(io, p)) return p;
    }
    std.debug.print("labelle-sdl2: could not pick a free backup path beside {s}\n", .{dst});
    return error.Sdl2StageFailed;
}

/// Undo a failed publish: drop the new copy and, when one was set aside,
/// put the previous DLL back.
fn restore(io: std.Io, had_previous: bool, backup: []const u8, dst: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteFile(io, dst) catch {};
    if (had_previous) cwd.rename(backup, cwd, dst, io) catch |err| {
        std.debug.print("labelle-sdl2: could not restore {s} from {s}: {s}\n", .{ dst, backup, @errorName(err) });
    };
}

/// Remove a marker, failing closed: only an absent one counts as removed.
fn dropMarker(io: std.Io, marker: []const u8) !void {
    if (fail_marker_delete_for_test) return error.Sdl2StageFailed;
    std.Io.Dir.cwd().deleteFile(io, marker) catch |err| switch (err) {
        error.FileNotFound => {},
        else => {
            std.debug.print("labelle-sdl2: could not remove the stale marker {s}: {s}\n", .{ marker, @errorName(err) });
            return error.Sdl2StageFailed;
        },
    };
}

/// Re-hash `dst` right before a destructive step: the user may have
/// replaced it since ownership was decided. This narrows the window to the
/// step itself; a concurrent edit landing between this check and the
/// delete/rename is out of scope: a concurrent writer to `zig-out/bin`
/// during the build hook (another process replacing the DLL mid-hook) is
/// not guarded against; closing it would need OS file locking.
fn changedSince(a: std.mem.Allocator, io: std.Io, dst: []const u8, seen: ?[]const u8) bool {
    return !eqlOpt(digestOf(a, io, dst), seen);
}

/// Returns true on failure (so a caller can roll back). The record goes to
/// a temporary file renamed over the marker, so the existing marker stays
/// intact until the new one is complete (#14): a failed or partial write
/// must not cost the provider its claim on the DLL it staged earlier. The
/// temporary file `<marker>.tmp-<16 hex>` is created exclusively, so a file
/// or symlink already at that path is never written through, truncated or
/// removed: only the one this call created is cleaned up.
fn writeMarker(io: std.Io, marker: []const u8, record: []const u8) bool {
    if (fail_marker_write_for_test) return true;
    const cwd = std.Io.Dir.cwd();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var attempts: usize = 0;
    const tmp, const file = while (attempts < 8) : (attempts += 1) {
        var rnd: [8]u8 = undefined;
        randomSuffix(io, &rnd);
        const name = std.fmt.bufPrint(&buf, "{s}.tmp-{x}", .{ marker, &rnd }) catch {
            std.debug.print("labelle-sdl2: the marker path {s} is too long\n", .{marker});
            return true;
        };
        const f = cwd.createFile(io, name, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return true,
        };
        break .{ name, f };
    } else {
        std.debug.print("labelle-sdl2: could not pick a free temporary name beside {s}\n", .{marker});
        return true;
    };
    // Flushed before the rename: after a crash the marker is then either the
    // old record or the complete new one, never an empty file (which would
    // read as no claim and hand the provider's DLL to the user).
    const written = if (file.writeStreamingAll(io, record)) file.sync(io) else |err| err;
    file.close(io);
    written catch {
        cwd.deleteFile(io, tmp) catch {};
        return true;
    };
    if (fail_marker_commit_for_test) {
        cwd.deleteFile(io, tmp) catch {};
        return true;
    }
    cwd.rename(tmp, cwd, marker, io) catch {
        cwd.deleteFile(io, tmp) catch {};
        return true;
    };
    return false;
}

/// 8 random bytes (16 hex chars once printed) for a fresh sibling name, or
/// the next of `forced_suffixes_for_test` while any are queued.
fn randomSuffix(io: std.Io, rnd: *[8]u8) void {
    if (forced_suffixes_for_test.len > 0) {
        rnd.* = forced_suffixes_for_test[0];
        forced_suffixes_for_test = forced_suffixes_for_test[1..];
        return;
    }
    io.random(rnd);
}

/// Test hook: suffixes `randomSuffix` hands out first, to force a collision.
var forced_suffixes_for_test: []const [8]u8 = &.{};

/// Test hooks: make the marker write / its commit (the rename) / removal fail.
var fail_marker_write_for_test = false;
var fail_marker_commit_for_test = false;
var fail_marker_delete_for_test = false;

/// `<target_dir>/zig-out/bin`: where the desktop build installs the exe.
pub fn binDir(a: std.mem.Allocator, target_dir: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ target_dir, "zig-out", "bin" });
}

// ── Tests ─────────────────────────────────────────────────────────────────

const testing = std.testing;

fn touch(io: std.Io, a: std.mem.Allocator, parts: []const []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(a, parts);
    if (std.fs.path.dirname(path)) |d| try std.Io.Dir.cwd().createDirPath(io, d);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

test "a DLL is found in lib/, then lib/../bin, then the provider cache" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // A contributed install whose lib/ holds the DLL.
    const contributed = try std.fs.path.join(a, &.{ root, "contributed", "lib" });
    try touch(io, a, &.{ contributed, "SDL2.dll" }, "dll");
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ contributed, "SDL2.dll" }), locateDll(a, io, sdl2.dll_name, contributed, null).?);
    // The upstream layout: lib/../bin/<name>, for SDL2 and SDL2_mixer alike.
    const upstream = try std.fs.path.join(a, &.{ root, "upstream", "lib" });
    try std.Io.Dir.cwd().createDirPath(io, upstream);
    try touch(io, a, &.{ root, "upstream", "bin", "SDL2.dll" }, "dll");
    try touch(io, a, &.{ root, "upstream", "bin", "SDL2_mixer.dll" }, "mixer");
    try testing.expect(std.mem.endsWith(u8, locateDll(a, io, sdl2.dll_name, upstream, null).?, "SDL2.dll"));
    try testing.expect(std.mem.endsWith(u8, locateDll(a, io, mixer_dll_name, upstream, null).?, "SDL2_mixer.dll"));
    // LABELLE_SDL2_LIB unset or empty: the cache.
    const cache = try std.fs.path.join(a, &.{ root, "cache", "lib" });
    try touch(io, a, &.{ cache, "SDL2.dll" }, "dll");
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ cache, "SDL2.dll" }), locateDll(a, io, sdl2.dll_name, null, cache).?);
    try testing.expect(locateDll(a, io, sdl2.dll_name, "", cache) != null);
    // An active LABELLE_SDL2_LIB without the DLL never falls back to the
    // cache (another SDL2 release than the linked import lib).
    const empty = try std.fs.path.join(a, &.{ root, "empty" });
    try testing.expect(locateDll(a, io, sdl2.dll_name, empty, cache) == null);
    try testing.expect(locateDll(a, io, sdl2.dll_name, empty, null) == null);
    // The cache has no mixer.
    try testing.expect(locateDll(a, io, mixer_dll_name, null, cache) == null);
}

test "stageDll copies beside the exe, keeps an identical copy and replaces a stale one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const target_dir = try std.fs.path.join(a, &.{ root, ".labelle", "bgfx_desktop" });
    const bin = try binDir(a, target_dir);
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const staged_path = try std.fs.path.join(a, &.{ bin, "SDL2.dll" });
    try touch(io, a, &.{ lib, "SDL2.dll" }, "the dll");
    // No bin dir yet: nothing to stage into.
    try testing.expectEqual(Outcome.no_bin_dir, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try touch(io, a, &.{ bin, "game.exe" }, "exe");
    // No DLL anywhere: reported, not an error.
    try testing.expectEqual(Outcome.not_found, try stageDll(a, io, bin, sdl2.dll_name, null, null));
    // A DLL the user put there (no marker) is never removed.
    try touch(io, a, &.{ bin, "SDL2.dll" }, "user's own");
    try testing.expectEqual(Outcome.not_found, try stageDll(a, io, bin, sdl2.dll_name, null, null));
    try testing.expect(sdl2.exists(io, staged_path));
    try std.Io.Dir.cwd().deleteFile(io, staged_path);
    // A user lib dir without the DLL: nothing staged, even with a cached one.
    const cache = try std.fs.path.join(a, &.{ root, "cache", "lib" });
    try touch(io, a, &.{ cache, "SDL2.dll" }, "cached dll");
    const no_dll = try std.fs.path.join(a, &.{ root, "user-without-dll", "lib" });
    try testing.expectEqual(Outcome.not_found, try stageDll(a, io, bin, sdl2.dll_name, no_dll, cache));
    try testing.expect(!sdl2.exists(io, staged_path));
    const out = try stageDll(a, io, bin, sdl2.dll_name, lib, null);
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ lib, "SDL2.dll" }), out.staged);
    try testing.expectEqualStrings("the dll", try std.Io.Dir.cwd().readFileAlloc(io, staged_path, a, .limited(64)));
    // Identical: left alone.
    try testing.expectEqual(Outcome.up_to_date, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    // The source changed (same size, other bytes; then another size): replaced.
    try touch(io, a, &.{ lib, "SDL2.dll" }, "THE DLL");
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try testing.expectEqualStrings("THE DLL", try std.Io.Dir.cwd().readFileAlloc(io, staged_path, a, .limited(64)));
    try touch(io, a, &.{ lib, "SDL2.dll" }, "a newer, larger dll");
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try testing.expectEqualStrings("a newer, larger dll", try std.Io.Dir.cwd().readFileAlloc(io, staged_path, a, .limited(64)));
    // The selected SDK loses its DLL: our staged copy is removed (with its
    // marker), so PATH is consulted again.
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ lib, "SDL2.dll" }));
    try testing.expectEqual(Outcome.removed_stale, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expect(!sdl2.exists(io, staged_path));
    try testing.expectEqual(Outcome.not_found, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
}

test "a staged DLL the user replaced is neither overwritten nor deleted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const dst = try std.fs.path.join(a, &.{ bin, "SDL2.dll" });
    const marker = try markerPath(a, bin, "SDL2.dll");
    try touch(io, a, &.{ bin, "game.exe" }, "exe");
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider dll");
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    // The marker records the staged size and SHA-256.
    const rec = try std.Io.Dir.cwd().readFileAlloc(io, marker, a, .limited(256));
    try testing.expect(std.mem.startsWith(u8, rec, "12 "));
    try testing.expectEqual(@as(usize, 3 + 64), rec.len);
    // The user swaps in their own build: a changed source doesn't overwrite it.
    try touch(io, a, &.{ bin, "SDL2.dll" }, "user's patched dll");
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider dll v2");
    try testing.expectEqual(Outcome.user_owned, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expectEqualStrings("user's patched dll", try std.Io.Dir.cwd().readFileAlloc(io, dst, a, .limited(64)));
    // The marker no longer applies and is gone; a vanished source then
    // doesn't delete the user's DLL either.
    try testing.expect(!sdl2.exists(io, marker));
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ lib, "SDL2.dll" }));
    try testing.expectEqual(Outcome.not_found, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expect(sdl2.exists(io, dst));
    // An older-format marker (the source path) proves nothing: left alone.
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider dll v3");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "C:/old/lib/SDL2.dll" });
    try testing.expectEqual(Outcome.user_owned, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expectEqualStrings("user's patched dll", try std.Io.Dir.cwd().readFileAlloc(io, dst, a, .limited(64)));
}

test "an identical copy the user put there is never claimed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const dst = try std.fs.path.join(a, &.{ bin, "SDL2.dll" });
    const marker = try markerPath(a, bin, "SDL2.dll");
    try touch(io, a, &.{ lib, "SDL2.dll" }, "same dll");
    try touch(io, a, &.{ bin, "SDL2.dll" }, "same dll");
    try testing.expectEqual(Outcome.up_to_date, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expect(!sdl2.exists(io, marker));
    // So a vanished source leaves it too, and a changed one doesn't replace it.
    try touch(io, a, &.{ lib, "SDL2.dll" }, "newer dll");
    try testing.expectEqual(Outcome.user_owned, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ lib, "SDL2.dll" }));
    try testing.expectEqual(Outcome.not_found, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expectEqualStrings("same dll", try std.Io.Dir.cwd().readFileAlloc(io, dst, a, .limited(64)));
}

test "a replaced DLL loses its marker on every path, the identical one included" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const marker = try markerPath(a, bin, "SDL2.dll");
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider dll");
    try std.Io.Dir.cwd().createDirPath(io, bin);
    // Replaced by a file differing from the source: user_owned, marker gone.
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try touch(io, a, &.{ bin, "SDL2.dll" }, "user dll");
    try testing.expectEqual(Outcome.user_owned, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expect(!sdl2.exists(io, marker));
    // Replaced by a copy equal to a newer source: up_to_date, marker gone.
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ bin, "SDL2.dll" }));
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v2");
    try touch(io, a, &.{ bin, "SDL2.dll" }, "provider v2");
    try testing.expectEqual(Outcome.up_to_date, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expect(!sdl2.exists(io, marker));
    // The staged DLL deleted by hand: the marker goes with it.
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ bin, "SDL2.dll" }));
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ bin, "SDL2.dll" }));
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ lib, "SDL2.dll" }));
    try testing.expectEqual(Outcome.not_found, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expect(!sdl2.exists(io, marker));
}

test "a destination that can't be read is never replaced or deleted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const dst = try std.fs.path.join(a, &.{ bin, "SDL2.dll" });
    const marker = try markerPath(a, bin, "SDL2.dll");
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider dll");
    // A destination that exists but can't be hashed (here a directory).
    try touch(io, a, &.{ dst, "inside" }, "x");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "12 0000" });
    try testing.expectEqual(Outcome.unreadable, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ lib, "SDL2.dll" }));
    try testing.expectEqual(Outcome.unreadable, try stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expect(sdl2.exists(io, try std.fs.path.join(a, &.{ dst, "inside" })));
}

test "a DLL whose marker can't be written is not left published" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const dst = try std.fs.path.join(a, &.{ bin, "SDL2.dll" });
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider dll");
    try std.Io.Dir.cwd().createDirPath(io, bin);
    fail_marker_write_for_test = true;
    defer fail_marker_write_for_test = false;
    try testing.expectError(error.Sdl2StageFailed, stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expect(!sdl2.exists(io, dst));
    fail_marker_write_for_test = false;
    // The next build stages it normally.
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try testing.expect(sdl2.exists(io, dst));
}

test "the marker records the published DLL's digest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const dst = try std.fs.path.join(a, &.{ bin, "SDL2.dll" });
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider dll");
    try std.Io.Dir.cwd().createDirPath(io, bin);
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try testing.expectEqualStrings(digestOf(a, io, dst).?, recorded(a, io, try markerPath(a, bin, "SDL2.dll")).?);
    // A changed-on-disk check sees a replacement made after ownership was read.
    const seen = digestOf(a, io, dst);
    try testing.expect(!changedSince(a, io, dst, seen));
    try touch(io, a, &.{ bin, "SDL2.dll" }, "user swapped it in");
    try testing.expect(changedSince(a, io, dst, seen));
}

test "replacing our DLL keeps the previous one when recording the new one fails" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const dst = try std.fs.path.join(a, &.{ bin, "SDL2.dll" });
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v1");
    try std.Io.Dir.cwd().createDirPath(io, bin);
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v2");
    fail_marker_write_for_test = true;
    defer fail_marker_write_for_test = false;
    try testing.expectError(error.Sdl2StageFailed, stageDll(a, io, bin, sdl2.dll_name, lib, null));
    // v1 is back, still ours (its marker untouched), and no backup is left.
    try testing.expectEqualStrings("provider v1", try std.Io.Dir.cwd().readFileAlloc(io, dst, a, .limited(64)));
    try testing.expectEqualStrings(digestOf(a, io, dst).?, recorded(a, io, try markerPath(a, bin, "SDL2.dll")).?);
    try testing.expectEqual(@as(usize, 0), try countBackups(io, bin));
    // Once recording works, v2 replaces it and the backup is cleaned up.
    fail_marker_write_for_test = false;
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try testing.expectEqualStrings("provider v2", try std.Io.Dir.cwd().readFileAlloc(io, dst, a, .limited(64)));
    try testing.expectEqual(@as(usize, 0), try countBackups(io, bin));
}

/// Backups `stageDll` made (`*.labelle-sdl2-old-<16 hex>`) still in `bin`.
fn countBackups(io: std.Io, bin: []const u8) !usize {
    return countNamed(io, bin, ".labelle-sdl2-old-");
}

/// Entries of `bin` named `<anything><tag><16 lowercase hex>`: the fresh
/// names this file generates, and nothing else.
fn countNamed(io: std.Io, bin: []const u8, tag: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, bin, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |e| {
        if (isGeneratedName(e.name, tag)) n += 1;
    }
    return n;
}

fn isGeneratedName(name: []const u8, tag: []const u8) bool {
    if (name.len < tag.len + 16) return false;
    const hex = name[name.len - 16 ..];
    if (!std.mem.endsWith(u8, name[0 .. name.len - 16], tag)) return false;
    for (hex) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

test "generated names are matched exactly" {
    try testing.expect(isGeneratedName("SDL2.dll.labelle-sdl2-old-0123456789abcdef", ".labelle-sdl2-old-"));
    try testing.expect(!isGeneratedName("SDL2.dll.labelle-sdl2-old", ".labelle-sdl2-old-"));
    try testing.expect(!isGeneratedName("SDL2.dll.labelle-sdl2-old-x", ".labelle-sdl2-old-"));
    try testing.expect(!isGeneratedName("SDL2.dll.labelle-sdl2-old-0123456789ABCDEF", ".labelle-sdl2-old-"));
    try testing.expect(!isGeneratedName("notlabelle-sdl2-old-0123456789abcdef", ".labelle-sdl2-old-"));
}

test "a file already at the next fresh name is skipped, never touched (#14 review)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const dst = try std.fs.path.join(a, &.{ bin, "SDL2.dll" });
    const marker = try markerPath(a, bin, "SDL2.dll");
    const s: [8]u8 = .{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef };
    try std.Io.Dir.cwd().createDirPath(io, bin);
    // The first temporary marker name is taken by someone else's file.
    const taken_tmp = try a.print("{s}.tmp-0123456789abcdef", .{marker});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = taken_tmp, .data = "user's tmp" });
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v1");
    forced_suffixes_for_test = &.{s};
    defer forced_suffixes_for_test = &.{};
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try testing.expectEqual(@as(usize, 0), forced_suffixes_for_test.len);
    try testing.expectEqualStrings("user's tmp", try std.Io.Dir.cwd().readFileAlloc(io, taken_tmp, a, .limited(64)));
    try testing.expectEqualStrings(digestOf(a, io, dst).?, recorded(a, io, marker).?);
    // The first backup name is taken too.
    const taken_bak = try a.print("{s}.labelle-sdl2-old-0123456789abcdef", .{dst});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = taken_bak, .data = "user's backup" });
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v2");
    forced_suffixes_for_test = &.{s};
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try testing.expectEqual(@as(usize, 0), forced_suffixes_for_test.len);
    try testing.expectEqualStrings("user's backup", try std.Io.Dir.cwd().readFileAlloc(io, taken_bak, a, .limited(64)));
    try testing.expectEqualStrings("provider v2", try std.Io.Dir.cwd().readFileAlloc(io, dst, a, .limited(64)));
    // Only the user's two files carry generated-looking names.
    try testing.expectEqual(@as(usize, 1), try countBackups(io, bin));
    try testing.expectEqual(@as(usize, 1), try countNamed(io, bin, ".labelle-sdl2.tmp-"));
}

test "a file already beside the marker is never written through or removed (#14 review)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const marker = try markerPath(a, bin, "SDL2.dll");
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v1");
    try std.Io.Dir.cwd().createDirPath(io, bin);
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    const v1_record = recorded(a, io, marker).?;
    // Something the provider didn't make at the old fixed temporary name.
    // (A fresh `<marker>.tmp-<hex>` is created exclusively, so a file or
    // symlink already there is skipped, never opened.)
    const plain = try a.print("{s}.tmp", .{marker});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = plain, .data = "user's file" });
    // A failed commit leaves both untouched and the old record intact.
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v2");
    fail_marker_commit_for_test = true;
    defer fail_marker_commit_for_test = false;
    try testing.expectError(error.Sdl2StageFailed, stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expectEqualStrings(v1_record, recorded(a, io, marker).?);
    try testing.expectEqualStrings("user's file", try std.Io.Dir.cwd().readFileAlloc(io, plain, a, .limited(64)));
    // And a successful one too.
    fail_marker_commit_for_test = false;
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try testing.expectEqualStrings("user's file", try std.Io.Dir.cwd().readFileAlloc(io, plain, a, .limited(64)));
    try testing.expectEqual(@as(usize, 0), try countNamed(io, bin, ".labelle-sdl2.tmp-"));
}

test "a marker whose replacement fails to commit keeps its previous record (#14)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const dst = try std.fs.path.join(a, &.{ bin, "SDL2.dll" });
    const marker = try markerPath(a, bin, "SDL2.dll");
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v1");
    try std.Io.Dir.cwd().createDirPath(io, bin);
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    const v1_record = recorded(a, io, marker).?;
    // The new record is written but its rename never happens.
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v2");
    fail_marker_commit_for_test = true;
    defer fail_marker_commit_for_test = false;
    try testing.expectError(error.Sdl2StageFailed, stageDll(a, io, bin, sdl2.dll_name, lib, null));
    // v1 and its record are intact, and no temporary marker is left.
    try testing.expectEqualStrings("provider v1", try std.Io.Dir.cwd().readFileAlloc(io, dst, a, .limited(64)));
    try testing.expectEqualStrings(v1_record, recorded(a, io, marker).?);
    try testing.expectEqual(@as(usize, 0), try countNamed(io, bin, ".labelle-sdl2.tmp-"));
    // So the next build still owns v1 and replaces it.
    fail_marker_commit_for_test = false;
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try testing.expectEqualStrings("provider v2", try std.Io.Dir.cwd().readFileAlloc(io, dst, a, .limited(64)));
    try testing.expectEqualStrings(digestOf(a, io, dst).?, recorded(a, io, marker).?);
}

test "a file already at a backup path is never deleted (#14)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    const dst = try std.fs.path.join(a, &.{ bin, "SDL2.dll" });
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v1");
    try std.Io.Dir.cwd().createDirPath(io, bin);
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    // The old fixed backup name, holding something the provider didn't make.
    const old_style = try a.print("{s}.labelle-sdl2-old", .{dst});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = old_style, .data = "user's backup" });
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider v2");
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try testing.expectEqualStrings("provider v2", try std.Io.Dir.cwd().readFileAlloc(io, dst, a, .limited(64)));
    try testing.expectEqualStrings("user's backup", try std.Io.Dir.cwd().readFileAlloc(io, old_style, a, .limited(64)));
    try testing.expectEqual(@as(usize, 0), try countBackups(io, bin));
}

test "a stale marker that can't be removed fails the stage instead of lingering" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bin = try std.fs.path.join(a, &.{ root, "bin" });
    const lib = try std.fs.path.join(a, &.{ root, "sdl", "lib" });
    try touch(io, a, &.{ lib, "SDL2.dll" }, "provider dll");
    try std.Io.Dir.cwd().createDirPath(io, bin);
    _ = (try stageDll(a, io, bin, sdl2.dll_name, lib, null)).staged;
    try touch(io, a, &.{ bin, "SDL2.dll" }, "user dll");
    fail_marker_delete_for_test = true;
    defer fail_marker_delete_for_test = false;
    try testing.expectError(error.Sdl2StageFailed, stageDll(a, io, bin, sdl2.dll_name, lib, null));
    try testing.expectEqualStrings("user dll", try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ bin, "SDL2.dll" }), a, .limited(64)));
}
