/* The SDL2 API, translated to Zig by the build (`addSdlBindings` in
 * build.zig) and imported by src/sdl.zig as the `sdl_c` module.
 *
 * SDL_DISABLE_ARM_NEON_H keeps SDL_cpuinfo.h from including <arm_neon.h>.
 * The Zig side uses no NEON intrinsics, and the header is thousands of
 * declarations the C translation would otherwise have to get through (under
 * Zig 0.16's `@cImport` on macOS arm64 it failed outright). SDL still uses
 * NEON internally in its precompiled library. */
#define SDL_DISABLE_ARM_NEON_H 1
#include <SDL2/SDL.h>
