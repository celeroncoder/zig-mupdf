//! Images drawn on a page (PyMuPDF `page.get_image_info()`).
//!
//! PyMuPDF builds a structured-text page with `TEXT_PRESERVE_IMAGES` (with
//! the page rotation temporarily set to 0) and reports every image block.
//! That counts each *draw*, not each image object: an image drawn twice is
//! two entries, inline images and images inside form XObjects and
//! annotation appearances are included, and so are shadings (`sh`, shading
//! patterns), which MuPDF's text device turns into image blocks. Draws with
//! a fill alpha below 0.5 are skipped.
//!
//! `Page.getImageInfo` runs that same pass. `Page.countImages` returns the
//! same count with a device that only counts image and shading draws.

const std = @import("std");
const c = @import("c.zig");
const Error = @import("error.zig").Error;
const cancel = @import("cancel.zig");
const document = @import("document.zig");
const Page = document.Page;
const Rect = document.Rect;
const Matrix = document.Matrix;

/// Options for `Page.getImageInfo` (PyMuPDF `get_image_info(hashes, xrefs)`).
pub const ImageInfoOptions = struct {
    /// Fill `digest` with the MD5 of each decoded image. Images without a
    /// compressed stream then report `size = width * height * n` instead of 0,
    /// as in PyMuPDF.
    hashes: bool = false,
    /// Fill `xref` by matching digests against the images PyMuPDF's
    /// `page.get_images()` lists for the page. Implies `hashes` for PDFs;
    /// ignored for other document types.
    xrefs: bool = false,
};

/// One image draw on a page: one dict of PyMuPDF's `get_image_info()`.
pub const PageImageInfo = struct {
    /// Index of the block in the page's text page (`"number"`); text blocks count too.
    number: i32,
    /// Area covered on the page (`"bbox"`), in unrotated page coordinates.
    bbox: Rect,
    /// Image space to page space (`"transform"`), in unrotated page coordinates.
    transform: Matrix,
    /// Width in pixels (`"width"`).
    width: i32,
    /// Height in pixels (`"height"`).
    height: i32,
    /// Colorants of the colorspace (`"colorspace"`), 0 for image masks.
    components: i32,
    /// Colorspace name (`"cs-name"`), e.g. "DeviceRGB"; "None" for image masks.
    cs_name: []const u8,
    /// Horizontal resolution (`"xres"`).
    xres: i32,
    /// Vertical resolution (`"yres"`).
    yres: i32,
    /// Bits per component (`"bpc"`).
    bpc: i32,
    /// Compressed stream size (`"size"`); 0 for images held decoded (inline
    /// uncompressed images, shadings) unless `hashes` is set.
    size: u64,
    /// Whether the image has a soft mask or explicit mask (`"has-mask"`).
    has_mask: bool,
    /// MD5 of the decoded image (`"digest"`); null unless `hashes`/`xrefs`,
    /// or if the image fails to decode.
    digest: ?[16]u8 = null,
    /// Image XObject this draw shows (`"xref"`), 0 if none matched (inline
    /// images, shadings) or `xrefs` was not requested.
    xref: i32 = 0,
};

/// Result of `Page.getImageInfo`. Call `deinit` to free it.
pub const PageImageInfoList = struct {
    items: []PageImageInfo,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *PageImageInfoList) void {
        for (self.items) |item| self.allocator.free(item.cs_name);
        self.allocator.free(self.items);
        self.items = &.{};
    }
};

/// See `Page.getImageInfo`.
pub fn getImageInfo(page: *Page, allocator: std.mem.Allocator, options: ImageInfoOptions) Error!PageImageInfoList {
    const ctx = page.doc.ctx.ptr;
    const pdf_page = c.c.pdf_page_from_fz_page(ctx, page.ptr);
    const xrefs = options.xrefs and pdf_page != null;
    const hashes = options.hashes or xrefs;

    var raw: [*c]c.c.mupdf_shim_drawn_image = null;
    const n = c.c.mupdf_shim_page_drawn_images(ctx, page.ptr, @intFromBool(hashes), &raw);
    if (n < 0) return cancel.errorOr(ctx, Error.TextExtractionFailed);
    defer c.c.mupdf_shim_drop_drawn_images(ctx, raw, n);
    const count: usize = @intCast(n);
    if (count == 0) return .{ .items = &.{}, .allocator = allocator };

    const items = allocator.alloc(PageImageInfo, count) catch return Error.OutOfMemory;
    var filled: usize = 0;
    errdefer {
        for (items[0..filled]) |item| allocator.free(item.cs_name);
        allocator.free(items);
    }

    for (0..count) |i| {
        const e = raw[i];
        const name = allocator.dupe(u8, std.mem.span(e.cs_name)) catch return Error.OutOfMemory;
        items[i] = .{
            .number = e.number,
            .bbox = .{ .x0 = e.bbox.x0, .y0 = e.bbox.y0, .x1 = e.bbox.x1, .y1 = e.bbox.y1 },
            .transform = Matrix.fromC(e.transform),
            .width = e.width,
            .height = e.height,
            .components = e.cs_n,
            .cs_name = name,
            .xres = e.xres,
            .yres = e.yres,
            .bpc = e.bpc,
            .size = @intCast(@max(e.size, 0)),
            .has_mask = e.has_mask != 0,
            .digest = if (e.has_digest != 0) e.digest else null,
        };
        filled += 1;
    }

    // Decodes every image on the page, one uninterruptible step each.
    if (xrefs and count > 0) {
        try cancel.check(ctx);
        try assignXrefs(page, pdf_page.?, items);
    }

    return .{ .items = items, .allocator = allocator };
}

/// PyMuPDF: `digests = {Pixmap(doc, xref).digest: xref for xref in get_images()}`
/// (a later xref wins on equal digests), then `item["xref"] = digests.get(item["digest"], 0)`.
fn assignXrefs(page: *Page, pdf_page: *c.c.pdf_page, items: []PageImageInfo) Error!void {
    const ctx = page.doc.ctx.ptr;
    var raw: [*c]c.c.mupdf_shim_xref_digest = null;
    const n = c.c.mupdf_shim_page_image_xref_digests(ctx, pdf_page, &raw);
    if (n < 0) return Error.MupdfError;
    if (n == 0) return;
    defer c.c.mupdf_shim_free_xref_digests(ctx, raw);
    const digests = raw[0..@intCast(n)];

    for (items) |*item| {
        const d = item.digest orelse continue;
        var i = digests.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, &digests[i].digest, &d)) {
                item.xref = digests[i].xref;
                break;
            }
        }
    }
}

/// See `Page.countImages`.
pub fn countImages(page: *Page) Error!usize {
    const n = c.c.mupdf_shim_page_count_drawn_images(page.doc.ctx.ptr, page.ptr);
    if (n < 0) return cancel.errorOr(page.doc.ctx.ptr, Error.MupdfError);
    return @intCast(n);
}
