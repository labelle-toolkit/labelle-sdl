//! Link check for the audio module (#16). Built by `zig build test` as a
//! test binary that imports only `audio` and links SDL2 by hand, like a
//! generated game. Referencing the functions below puts their Mix_* calls in
//! the link, so the binary only links if the audio module brings SDL2_mixer.

const std = @import("std");
const audio = @import("audio");

test "the audio module links SDL2_mixer for the game that imports it (#16)" {
    // The three symbols from #16 (Mix_FreeChunk, Mix_FreeMusic and
    // Mix_CloseAudio) are all called from deinit; the rest cover loading.
    std.mem.doNotOptimizeAway(&audio.deinit);
    std.mem.doNotOptimizeAway(&audio.loadSound);
    std.mem.doNotOptimizeAway(&audio.loadMusic);
}
