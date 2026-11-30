/// Shared SDL2 bindings — all backend modules import this to avoid opaque type mismatch.
///
/// `c` is src/sdl_c.h (`SDL2/SDL.h`) translated to Zig by the build
/// (`addSdlBindings` in build.zig); Zig 0.17 removed `@cImport`.
pub const c = @import("sdl_c");
