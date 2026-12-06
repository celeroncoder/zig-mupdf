//! Font and hyphenation data that MuPDF expects to find linked in, for the
//! optional parts of the build (`-Dcjk-fonts`, `-Dhtml`).
//!
//! MuPDF's own build turns each file into a C array named `_binary_<name>`
//! plus a `_binary_<name>_size`. This file exports the same symbols straight
//! from the files in the MuPDF tree, so that no multi-megabyte generated
//! sources are checked in. The data is constant: it lives in the read-only
//! part of the binary and a page of it costs memory only once it is read.

const build_options = @import("build_options");

comptime {
    if (build_options.cjk_fonts) {
        embed("DroidSansFallback_ttf", @embedFile("DroidSansFallback.ttf"));
    }
    if (build_options.html) {
        embed("CharisSIL_cff", @embedFile("CharisSIL.cff"));
        embed("CharisSIL_Italic_cff", @embedFile("CharisSIL-Italic.cff"));
        embed("CharisSIL_Bold_cff", @embedFile("CharisSIL-Bold.cff"));
        embed("CharisSIL_BoldItalic_cff", @embedFile("CharisSIL-BoldItalic.cff"));
        embed("hyph_all_zip", @embedFile("hyph-all.zip"));
    }
}

fn embed(comptime name: []const u8, comptime data: []const u8) void {
    const Blob = struct {
        const bytes: [data.len]u8 = data[0..data.len].*;
        const size: c_uint = data.len;
    };
    @export(&Blob.bytes, .{ .name = "_binary_" ++ name });
    @export(&Blob.size, .{ .name = "_binary_" ++ name ++ "_size" });
}
