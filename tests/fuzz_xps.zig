//! Structure-aware fuzz loop for MuPDF's XPS interpreter (KHU-28).
//!
//! tests/fuzz.zig mutates bytes of whole files. An XPS is a ZIP of XML parts,
//! so few of those mutants get past the container, and almost none reach the
//! parsers for path geometry, transforms, brushes and glyph indices that the
//! page XML feeds. This loop writes the page XML itself: a random tree of
//! `Path`, `Canvas` and `Glyphs` elements whose attributes are built from the
//! XPS mini-languages (abbreviated path geometry, point lists, matrices,
//! colours, dash arrays, tile viewports, resource references) with a heavy
//! dose of malformed tokens, sometimes followed by byte-level damage. Each
//! page goes into an otherwise valid one-page XPS (stored ZIP) and through
//! open -> load -> bounds -> hasDrawings -> countDrawings -> text ->
//! countImages -> getImageInfo -> render.
//!
//! It was written after `Data="Z 10,10 ..."` turned out to loop forever in
//! xps_parse_abbreviated_geometry (patches/mupdf/0001), to look for more of
//! the same, and found patches 0002 to 0004.
//!
//! Every page runs under a processing deadline (`deadline_ms`, a
//! `mupdf.CancelToken` on a `mupdf.Watchdog`), as it would in the server.
//! XPS can describe exponential work in a few hundred bytes (a tiling brush
//! whose tile contains a tiling brush, ...); MuPDF polls its cookie between
//! page elements, so the deadline stops those pages, and the summary counts
//! them. What the loop looks for is the rest: a page that is still running
//! `hang_limit_s` later, because MuPDF is stuck somewhere it does not poll.
//!
//! Pass criteria: the loop finishes (an escaped MuPDF exception or a crash
//! ends the process) and no page outlives `hang_limit_s` (the monitor exits 3
//! and names the iteration; the page is in zig-out/fuzz-xps-current.fpage,
//! the document in .xps).
//!
//! Modes (third argument):
//!   full       everything, including rasterising every page (default)
//!   no-render  everything except rasterisation: the XPS interpreter alone
//!   no-dash    like full, but no page has a StrokeDashArray
//!
//! `full` found three stalls in MuPDF's shared rasteriser (patches 0005 and
//! 0006); `no-render` and `no-dash` were how the search carried on past them,
//! and remain useful for bisecting.
//!
//! Pages larger than `max_render_pixels` or `max_page_side` are neither rendered nor asked for
//! their image list: both rasterise at page size (`getImageInfo` turns every
//! shading into an image), and that work is proportional to the page area,
//! which the document chooses. That is a cost, not a hang, and no deadline
//! reaches inside it (see docs/PROCESSING_LIMITS.md).
//!
//! Usage:
//!   zig build fuzz-xps -- [iterations] [seed] [mode]
//!   zig-out/bin/mupdf-fuzz-xps 200000 1 no-render

const std = @import("std");
const mupdf = @import("mupdf");
const common = @import("fuzz_common.zig");

/// Processing deadline per page. Ordinary pages of this size take microseconds.
const deadline_ms = 1000;
/// A page still running this long after it started was not stopped by the
/// deadline: a hang.
const hang_limit_s = 20;
const max_render_pixels: f32 = 1_000_000;
const max_page_side: f32 = 16384;
const max_depth = 4;

var quiet_messages: usize = 0;

fn onMessage(_: ?*anyopaque, message: [*c]const u8) callconv(.c) void {
    const msg = std.mem.span(message);
    if (std.mem.indexOf(u8, msg, "aborting process") != null) {
        std.debug.print("FATAL: {s}\n", .{msg});
    } else {
        quiet_messages += 1;
    }
}

const Mode = enum { full, @"no-render", @"no-dash" };

const Gen = struct {
    rng: std.Random,
    out: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    dashes: bool = true,

    fn put(g: *Gen, text: []const u8) void {
        g.out.appendSlice(g.alloc, text) catch @panic("OOM");
    }

    fn print(g: *Gen, comptime fmt: []const u8, args: anytype) void {
        g.out.print(g.alloc, fmt, args) catch @panic("OOM");
    }

    fn chance(g: *Gen, percent: u8) bool {
        return g.rng.uintLessThan(u8, 100) < percent;
    }

    fn pick(g: *Gen, comptime T: type, items: []const T) T {
        return items[g.rng.uintLessThan(usize, items.len)];
    }

    /// A number as an attribute would spell it, or something that only
    /// looks like one.
    fn number(g: *Gen) void {
        switch (g.rng.uintLessThan(u8, 20)) {
            0...8 => g.print("{d}", .{g.rng.intRangeAtMost(i32, -20, 220)}),
            9...11 => g.print("{d}.{d}", .{ g.rng.intRangeAtMost(i32, -5, 200), g.rng.uintLessThan(u32, 1000) }),
            12 => g.put(g.pick([]const u8, &.{ "0", "-0", "00", "+1", "1.", ".5", "-.5" })),
            13 => g.print("{d}e{d}", .{ g.rng.intRangeAtMost(i32, -9, 9), g.rng.intRangeAtMost(i32, -40, 40) }),
            14 => g.put(g.pick([]const u8, &.{ "1e309", "-1e309", "1e-400", "9999999999999999999999", "-2147483649", "4294967296", "1e38", "3.5e38" })),
            15 => g.put(g.pick([]const u8, &.{ "NaN", "Infinity", "-Infinity", "nan", "inf", "0x10", "1,5" })),
            16 => g.put(g.pick([]const u8, &.{ "-", "+", ".", "e", "E", "+-", "-.", "1e", "1e+", "1.2.3", "--1", "1-1", "1+1", "1e1e1" })),
            17 => g.put(g.pick([]const u8, &.{ "0.0000001", "1000000", "-1000000", "16777217", "0.1e-30" })),
            else => {}, // nothing where a number belongs
        }
    }

    fn separator(g: *Gen) void {
        g.put(switch (g.rng.uintLessThan(u8, 12)) {
            0...5 => " ",
            6...8 => ",",
            9 => ", ",
            10 => "",
            else => g.pick([]const u8, &.{ "  ", ",,", " , ", "\t", "\n", ";" }),
        });
    }

    /// Abbreviated path geometry (`Data`, `Clip`, `Figures`): commands with
    /// roughly the right number of operands, and often not.
    fn pathData(g: *Gen) void {
        if (g.chance(15)) g.print("F{s}{d} ", .{ if (g.chance(50)) " " else "", g.rng.uintLessThan(u8, 3) });
        const commands = "MmLlHhVvCcSsQqAaZz";
        const arity = [_]u8{ 2, 2, 2, 2, 1, 1, 1, 1, 6, 6, 4, 4, 4, 4, 7, 7, 0, 0 };
        const n = g.rng.uintLessThan(usize, 24);
        for (0..n) |_| {
            switch (g.rng.uintLessThan(u8, 20)) {
                0...13 => {
                    // Close-path gets extra weight: it is the command that
                    // takes no operands.
                    const i = if (g.chance(25)) 16 + g.rng.uintLessThan(usize, 2) else g.rng.uintLessThan(usize, commands.len);
                    g.out.append(g.alloc, commands[i]) catch @panic("OOM");
                    if (g.chance(80)) g.put(" ");
                    // Usually the right number of operands, in one to three
                    // repeats; sometimes too few or too many.
                    var operands: usize = @as(usize, arity[i]) * (1 + g.rng.uintLessThan(usize, 3));
                    if (g.chance(25)) operands = g.rng.uintLessThan(usize, 10);
                    for (0..operands) |_| {
                        g.number();
                        g.separator();
                    }
                },
                14, 15 => { // bare numbers
                    for (0..1 + g.rng.uintLessThan(usize, 5)) |_| {
                        g.number();
                        g.separator();
                    }
                },
                16, 17 => { // letters that are not commands
                    g.put(g.pick([]const u8, &.{ "X", "x", "e", "E", "N", "n", "T", "ZZ", "zZ", "Mz", "ZM", "F", "f", "B", "?" }));
                    if (g.chance(50)) g.put(" ");
                },
                else => g.separator(),
            }
        }
    }

    fn points(g: *Gen) void {
        for (0..g.rng.uintLessThan(usize, 9)) |_| {
            g.number();
            if (g.chance(90)) g.put(",");
            g.number();
            g.separator();
        }
    }

    fn numberList(g: *Gen, count: usize) void {
        const n = if (g.chance(80)) count else g.rng.uintLessThan(usize, count + 4);
        for (0..n) |i| {
            if (i > 0) g.put(if (g.chance(85)) "," else " ");
            g.number();
        }
    }

    fn color(g: *Gen) void {
        switch (g.rng.uintLessThan(u8, 12)) {
            0...3 => g.print("#{X:0>6}", .{g.rng.uintLessThan(u32, 1 << 24)}),
            4, 5 => g.print("#{X:0>8}", .{g.rng.int(u32)}),
            6 => {
                g.put("sc#");
                g.numberList(4);
            },
            7 => {
                g.put(g.pick([]const u8, &.{ "ContextColor /icc.icm ", "ContextColor ", "ContextColor /missing.icc 1" }));
                g.numberList(5);
            },
            8 => g.put(g.pick([]const u8, &.{ "{StaticResource brush}", "{StaticResource self}", "{StaticResource missing}", "{StaticResource geom}", "{StaticResource}", "{StaticResource " })),
            9 => g.put(g.pick([]const u8, &.{ "#", "#12", "#GGGGGG", "#1234567", "#123456789", "red", "", "sc#", "sc# ,,,," })),
            else => g.put("#000000"),
        }
    }

    fn attr(g: *Gen, name: []const u8, comptime body: fn (*Gen) void) void {
        g.print(" {s}=\"", .{name});
        body(g);
        g.put("\"");
    }

    fn matrix(g: *Gen) void {
        g.numberList(6);
    }

    fn rect(g: *Gen) void {
        g.numberList(4);
    }

    fn pointPair(g: *Gen) void {
        g.numberList(2);
    }

    fn scalar(g: *Gen) void {
        g.number();
    }

    fn dashArray(g: *Gen) void {
        for (0..g.rng.uintLessThan(usize, 7)) |i| {
            if (i > 0) g.put(" ");
            g.number();
        }
    }

    fn glyphIndices(g: *Gen) void {
        for (0..g.rng.uintLessThan(usize, 8)) |i| {
            if (i > 0) g.put(";");
            switch (g.rng.uintLessThan(u8, 8)) {
                0 => g.print("({d}:{d})", .{ g.rng.uintLessThan(u8, 5), g.rng.uintLessThan(u8, 5) }),
                1 => g.put(g.pick([]const u8, &.{ "(", "(1", "(1:", "(:)", "()", "(99999:99999)", "(0:0)" })),
                else => {},
            }
            if (g.chance(70)) g.number();
            for (0..g.rng.uintLessThan(usize, 4)) |_| {
                g.put(",");
                if (g.chance(70)) g.number();
            }
        }
    }

    fn commonAttrs(g: *Gen) void {
        if (g.chance(25)) g.attr("RenderTransform", matrix);
        if (g.chance(20)) g.attr("Clip", pathData);
        if (g.chance(20)) g.attr("Opacity", scalar);
        if (g.chance(8)) g.attr("OpacityMask", color);
    }

    fn tileAttrs(g: *Gen) void {
        if (g.chance(85)) g.attr("Viewbox", rect);
        if (g.chance(85)) g.attr("Viewport", rect);
        g.print(" TileMode=\"{s}\"", .{g.pick([]const u8, &.{ "None", "Tile", "FlipX", "FlipY", "FlipXY", "", "Bogus" })});
        if (g.chance(60)) g.put(" ViewboxUnits=\"Absolute\" ViewportUnits=\"Absolute\"");
        if (g.chance(30)) g.attr("Transform", matrix);
        if (g.chance(20)) g.attr("Opacity", scalar);
    }

    fn gradientStops(g: *Gen, tag: []const u8) void {
        g.print("<{s}.GradientStops>", .{tag});
        for (0..g.rng.uintLessThan(usize, 6)) |_| {
            g.put("<GradientStop");
            g.attr("Color", color);
            g.attr("Offset", scalar);
            g.put("/>");
        }
        g.print("</{s}.GradientStops>", .{tag});
    }

    /// A brush as the child element of `<owner.prop>`.
    fn brush(g: *Gen, depth: u8) void {
        switch (g.rng.uintLessThan(u8, 5)) {
            0 => {
                g.put("<SolidColorBrush");
                g.attr("Color", color);
                if (g.chance(30)) g.attr("Opacity", scalar);
                g.put("/>");
            },
            1 => {
                g.put("<LinearGradientBrush");
                g.attr("StartPoint", pointPair);
                g.attr("EndPoint", pointPair);
                g.print(" MappingMode=\"Absolute\" SpreadMethod=\"{s}\"", .{g.pick([]const u8, &.{ "Pad", "Reflect", "Repeat", "x" })});
                if (g.chance(40)) g.attr("Transform", matrix);
                g.put(">");
                g.gradientStops("LinearGradientBrush");
                g.put("</LinearGradientBrush>");
            },
            2 => {
                g.put("<RadialGradientBrush");
                g.attr("Center", pointPair);
                g.attr("GradientOrigin", pointPair);
                g.attr("RadiusX", scalar);
                g.attr("RadiusY", scalar);
                g.print(" MappingMode=\"Absolute\" SpreadMethod=\"{s}\"", .{g.pick([]const u8, &.{ "Pad", "Reflect", "Repeat", "" })});
                if (g.chance(40)) g.attr("Transform", matrix);
                g.put(">");
                g.gradientStops("RadialGradientBrush");
                g.put("</RadialGradientBrush>");
            },
            3 => {
                g.put("<VisualBrush");
                if (g.chance(15)) g.put(" x:Key=\"self\"");
                g.tileAttrs();
                if (g.chance(25)) {
                    g.print(" Visual=\"{s}\"/>", .{g.pick([]const u8, &.{ "{StaticResource self}", "{StaticResource geom}", "{StaticResource missing}", "" })});
                } else {
                    g.put("><VisualBrush.Visual>");
                    g.element(depth + 1);
                    g.put("</VisualBrush.Visual></VisualBrush>");
                }
            },
            else => {
                g.print("<ImageBrush ImageSource=\"{s}\"", .{g.pick([]const u8, &.{ "/missing.png", "/p1.fpage", "/doc.fdoc", "", "{ColorConvertedBitmap /a.png /b.icc}", "/../../x" })});
                g.tileAttrs();
                g.put("/>");
            },
        }
    }

    fn pathGeometry(g: *Gen) void {
        g.put("<PathGeometry");
        if (g.chance(40)) g.attr("Figures", pathData);
        if (g.chance(30)) g.print(" FillRule=\"{s}\"", .{g.pick([]const u8, &.{ "NonZero", "EvenOdd", "" })});
        if (g.chance(30)) g.attr("Transform", matrix);
        g.put(">");
        for (0..g.rng.uintLessThan(usize, 4)) |_| {
            g.put("<PathFigure");
            if (g.chance(90)) g.attr("StartPoint", pointPair);
            if (g.chance(50)) g.print(" IsClosed=\"{s}\"", .{g.pick([]const u8, &.{ "true", "false", "" })});
            if (g.chance(30)) g.print(" IsFilled=\"{s}\"", .{g.pick([]const u8, &.{ "true", "false" })});
            g.put(">");
            for (0..g.rng.uintLessThan(usize, 5)) |_| {
                switch (g.rng.uintLessThan(u8, 4)) {
                    0 => {
                        g.put("<PolyLineSegment");
                        g.attr("Points", points);
                    },
                    1 => {
                        g.put("<PolyBezierSegment");
                        g.attr("Points", points);
                    },
                    2 => {
                        g.put("<PolyQuadraticBezierSegment");
                        g.attr("Points", points);
                    },
                    else => {
                        g.put("<ArcSegment");
                        if (g.chance(90)) g.attr("Point", pointPair);
                        if (g.chance(90)) g.attr("Size", pointPair);
                        if (g.chance(90)) g.attr("RotationAngle", scalar);
                        g.print(" IsLargeArc=\"{s}\" SweepDirection=\"{s}\"", .{
                            g.pick([]const u8, &.{ "true", "false", "" }),
                            g.pick([]const u8, &.{ "Clockwise", "Counterclockwise", "" }),
                        });
                    },
                }
                if (g.chance(30)) g.print(" IsStroked=\"{s}\"", .{g.pick([]const u8, &.{ "true", "false" })});
                g.put("/>");
            }
            g.put("</PathFigure>");
        }
        g.put("</PathGeometry>");
    }

    fn element(g: *Gen, depth: u8) void {
        const kind = if (depth >= max_depth) g.rng.uintLessThan(u8, 8) else g.rng.uintLessThan(u8, 10);
        switch (kind) {
            0...5 => { // Path
                g.put("<Path");
                const inline_data = g.chance(65);
                if (inline_data) {
                    if (g.chance(10)) g.put(" Data=\"{StaticResource geom}\"") else g.attr("Data", pathData);
                }
                const fill_child = g.chance(30);
                const stroke_child = g.chance(10);
                if (!fill_child and g.chance(75)) g.attr("Fill", color);
                if (!stroke_child and g.chance(45)) g.attr("Stroke", color);
                if (g.chance(40)) g.attr("StrokeThickness", scalar);
                if (g.dashes and g.chance(25)) g.attr("StrokeDashArray", dashArray);
                if (g.chance(15)) g.attr("StrokeDashOffset", scalar);
                if (g.chance(15)) g.attr("StrokeMiterLimit", scalar);
                if (g.chance(20)) g.print(" StrokeDashCap=\"{s}\" StrokeStartLineCap=\"{s}\" StrokeEndLineCap=\"{s}\" StrokeLineJoin=\"{s}\"", .{
                    g.pick([]const u8, &.{ "Flat", "Round", "Square", "Triangle" }),
                    g.pick([]const u8, &.{ "Flat", "Round", "Square", "Triangle" }),
                    g.pick([]const u8, &.{ "Flat", "Round", "Square", "Triangle", "" }),
                    g.pick([]const u8, &.{ "Miter", "Round", "Bevel", "" }),
                });
                g.commonAttrs();
                g.put(">");
                if (!inline_data and g.chance(90)) {
                    g.put("<Path.Data>");
                    g.pathGeometry();
                    g.put("</Path.Data>");
                }
                if (fill_child) {
                    g.put("<Path.Fill>");
                    g.brush(depth);
                    g.put("</Path.Fill>");
                }
                if (stroke_child) {
                    g.put("<Path.Stroke>");
                    g.brush(depth);
                    g.put("</Path.Stroke>");
                }
                g.put("</Path>");
            },
            6, 7 => { // Glyphs: no font part exists, so these take the error paths
                g.print("<Glyphs FontUri=\"{s}\"", .{g.pick([]const u8, &.{ "/font.ttf", "/missing.odttf", "/p1.fpage", "", "/font.ttf#1", "/font.ttf#x" })});
                g.attr("FontRenderingEmSize", scalar);
                g.attr("OriginX", scalar);
                g.attr("OriginY", scalar);
                if (g.chance(70)) g.put(" UnicodeString=\"Hi {x} &#xD800;\"");
                if (g.chance(60)) g.attr("Indices", glyphIndices);
                if (g.chance(60)) g.attr("Fill", color);
                if (g.chance(20)) g.print(" StyleSimulations=\"{s}\" BidiLevel=\"{d}\" IsSideways=\"{s}\"", .{
                    g.pick([]const u8, &.{ "None", "BoldSimulation", "ItalicSimulation", "BoldItalicSimulation", "" }),
                    g.rng.uintLessThan(u8, 4),
                    g.pick([]const u8, &.{ "true", "false" }),
                });
                g.commonAttrs();
                g.put("/>");
            },
            else => { // Canvas
                g.put("<Canvas");
                g.commonAttrs();
                g.put(">");
                if (g.chance(15)) g.resources("Canvas", depth);
                for (0..g.rng.uintLessThan(usize, 4)) |_| g.element(depth + 1);
                g.put("</Canvas>");
            },
        }
    }

    fn resources(g: *Gen, owner: []const u8, depth: u8) void {
        g.print("<{s}.Resources><ResourceDictionary>", .{owner});
        if (g.chance(70)) {
            g.put("<PathGeometry x:Key=\"geom\"");
            g.attr("Figures", pathData);
            g.put("/>");
        }
        if (g.chance(60)) {
            g.put("<SolidColorBrush x:Key=\"brush\"");
            g.attr("Color", color);
            g.put("/>");
        }
        if (g.chance(30)) {
            // A brush that may refer to itself through its own visual.
            g.put("<VisualBrush x:Key=\"self\"");
            g.tileAttrs();
            g.put("><VisualBrush.Visual>");
            g.element(depth + 1);
            g.put("</VisualBrush.Visual></VisualBrush>");
        }
        g.print("</ResourceDictionary></{s}.Resources>", .{owner});
    }

    fn page(g: *Gen) void {
        g.put("<FixedPage xmlns=\"http://schemas.microsoft.com/xps/2005/06\" xmlns:x=\"http://schemas.microsoft.com/xps/2005/06/resourcedictionary-key\"");
        if (g.chance(90)) g.put(" Width=\"200\" Height=\"100\"") else {
            g.attr("Width", scalar);
            g.attr("Height", scalar);
        }
        g.put(" xml:lang=\"en\">");
        if (g.chance(35)) g.resources("FixedPage", 0);
        for (0..1 + g.rng.uintLessThan(usize, 5)) |_| g.element(0);
        g.put("</FixedPage>");
    }
};

/// Byte-level damage on top of the generated XML.
fn damage(rng: std.Random, xml: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator) !void {
    const tokens = [_][]const u8{ "Z", "z", " Z 1 ", "\"", "<", ">", "/>", "</Path>", "<Canvas>", "</Canvas>", "{StaticResource self}", "1e999", "-", ",", " ", "&#0;", "&lt;", "M", "A 1 1 0 1 1 ", "Data=\"Z 1\"", "Viewport=\"0,0,0,0\"", "Viewport=\"0,0,1e-9,1e-9\"", "Indices=\"x\"", "SpreadMethod=\"Repeat\"" };
    for (0..1 + rng.uintLessThan(usize, 4)) |_| {
        if (xml.items.len == 0) return;
        const pos = rng.uintLessThan(usize, xml.items.len);
        switch (rng.uintLessThan(u8, 5)) {
            0 => xml.items[pos] = rng.int(u8),
            1 => xml.items[pos] ^= @as(u8, 1) << rng.int(u3),
            2 => {
                const len = @min(xml.items.len - pos, 1 + rng.uintLessThan(usize, 16));
                xml.replaceRangeAssumeCapacity(pos, len, &.{});
            },
            3 => try xml.insertSlice(alloc, pos, tokens[rng.uintLessThan(usize, tokens.len)]),
            else => {
                const len = @min(xml.items.len - pos, 1 + rng.uintLessThan(usize, 48));
                const chunk = try alloc.dupe(u8, xml.items[pos .. pos + len]);
                defer alloc.free(chunk);
                try xml.insertSlice(alloc, rng.uintLessThan(usize, xml.items.len), chunk);
            },
        }
    }
}

const Stats = struct {
    opened: usize = 0,
    rendered: usize = 0,
    with_drawings: usize = 0,
};

fn exercise(ctx: *mupdf.Context, data: []const u8, alloc: std.mem.Allocator, stats: *Stats, render: bool) void {
    var doc = mupdf.Document.openFromMemory(ctx, data, ".xps") catch return;
    defer doc.deinit();
    const count = (doc.pageCount() catch return);
    if (count < 1) return;
    var page = doc.loadPage(0) catch return;
    defer page.deinit();
    stats.opened += 1;

    const b = page.bounds() catch return;
    if (page.hasDrawings() catch false) stats.with_drawings += 1;
    _ = page.countDrawings() catch 0;
    if (page.getText(alloc)) |text| alloc.free(text) else |_| {}
    _ = page.countImages() catch 0;

    const area = @abs(b.width() * b.height());
    if (!(area < max_render_pixels)) return; // also rejects NaN
    // A page of no width and 16 million units height has no area, and still
    // 16 million scanlines for every triangle of a shading.
    if (!(@abs(b.width()) < max_page_side and @abs(b.height()) < max_page_side)) return;
    if (page.getImageInfo(alloc, .{})) |list| {
        var l = list;
        l.deinit();
    } else |_| {}

    if (!render) return;
    var pix = page.toPixmap(1, 0) catch return;
    pix.deinit();
    stats.rendered += 1;
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var args = std.process.args();
    _ = args.skip();
    const iterations = if (args.next()) |s| try std.fmt.parseInt(usize, s, 10) else 20000;
    const seed = if (args.next()) |s| try std.fmt.parseInt(u64, s, 10) else 1;
    const mode = if (args.next()) |s| std.meta.stringToEnum(Mode, s) orelse return error.UnknownMode else Mode.full;

    var tracking = mupdf.testing.TrackingAllocator.init(std.heap.c_allocator);
    var ctx = try mupdf.Context.initWithOptions(tracking.fzAlloc(), null, 64 << 20);
    mupdf.c.c.fz_set_error_callback(ctx.ptr, onMessage, null);
    mupdf.c.c.fz_set_warning_callback(ctx.ptr, onMessage, null);

    var token = mupdf.CancelToken{};
    ctx.setCancelToken(&token);
    var watchdog = mupdf.Watchdog{};
    try watchdog.start();
    var deadline_stops: usize = 0;

    var monitor = common.HangMonitor{ .timer = try std.time.Timer.start(), .limit_s = hang_limit_s, .input_path = "zig-out/fuzz-xps-current.xps (page XML: .fpage)" };
    const monitor_thread = try std.Thread.spawn(.{}, common.HangMonitor.run, .{&monitor});

    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var xml = std.ArrayListUnmanaged(u8){};
    defer xml.deinit(alloc);
    var stats = Stats{};
    var slowest_ns: u64 = 0;
    var slowest_iter: usize = 0;

    std.fs.cwd().makePath("zig-out") catch {};
    std.debug.print("fuzz-xps: iterations={d}, seed={d}, mode={s}\n", .{ iterations, seed, @tagName(mode) });
    var timer = try std.time.Timer.start();
    for (0..iterations) |iter| {
        xml.clearRetainingCapacity();
        var gen = Gen{ .rng = rng, .out = &xml, .alloc = alloc, .dashes = mode != .@"no-dash" };
        gen.page();
        // Byte damage can duplicate a dash array into another element, which
        // is fine everywhere except in the mode that promises none.
        if (rng.uintLessThan(u8, 100) < 30) try damage(rng, &xml, alloc);
        if (mode == .@"no-dash") {
            while (std.mem.indexOf(u8, xml.items, "DashArray")) |at| xml.items[at] = 'X';
        }

        const data = try mupdf.testing.xpsDocument(alloc, xml.items);
        defer alloc.free(data);
        // Record what is being processed so a crash or hang can be reproduced.
        std.fs.cwd().writeFile(.{ .sub_path = "zig-out/fuzz-xps-current.fpage", .data = xml.items }) catch {};
        std.fs.cwd().writeFile(.{ .sub_path = "zig-out/fuzz-xps-current.xps", .data = data }) catch {};

        monitor.begin(iter);
        const started = timer.read();
        watchdog.arm(&token, deadline_ms * std.time.ns_per_ms);
        exercise(&ctx, data, alloc, &stats, mode != .@"no-render");
        watchdog.disarm(&token);
        const took = timer.read() - started;
        if (token.isCancelled()) {
            deadline_stops += 1;
            token.reset();
        } else if (took > slowest_ns) {
            slowest_ns = took;
            slowest_iter = iter;
        }
    }
    const secs = @as(f64, @floatFromInt(timer.read())) / 1e9;
    monitor.done.store(true, .monotonic);
    monitor_thread.join();
    watchdog.stop();
    ctx.deinit();

    std.debug.print("fuzz-xps: completed {d}/{d} iterations in {d:.1}s, 0 aborts, 0 hangs (limit {d} s per page); {d} pages stopped by the {d} ms deadline; slowest other page {d:.1} ms (iteration {d})\n", .{
        iterations, iterations, secs, hang_limit_s, deadline_stops, deadline_ms, @as(f64, @floatFromInt(slowest_ns)) / 1e6, slowest_iter,
    });
    std.debug.print("fuzz-xps: {d} pages opened, {d} had drawings, {d} rendered; {d} MuPDF errors/warnings handled; MuPDF memory still allocated after the context was dropped: {d} blocks, {d} bytes\n", .{
        stats.opened, stats.with_drawings, stats.rendered, quiet_messages, tracking.live_blocks, tracking.live_bytes,
    });
}
