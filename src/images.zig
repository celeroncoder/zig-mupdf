//! Image listing and raw image extraction, matching PyMuPDF's
//! `page.get_images(full=True)` and `doc.extract_image(xref)`.
//!
//! `Page.getImages` and `Document.extractImage` in document.zig call into
//! this file.

const std = @import("std");
const c = @import("c.zig");
const Error = @import("error.zig").Error;
const cancel = @import("cancel.zig");
const document = @import("document.zig");
const Document = document.Document;
const Page = document.Page;

/// One image used by a page: an entry of PyMuPDF `page.get_images(full=True)`,
/// which yields `(xref, smask, width, height, bpc, colorspace, alt_colorspace,
/// name, filter, referencer)`.
///
/// The strings are borrowed from the document: they stay valid while the
/// document is open and the image's objects are not replaced. Names are raw
/// PDF name bytes (PyMuPDF decodes them to `str`).
pub const ImageInfo = struct {
    /// Image xref (PyMuPDF `xref`). 0 for an image dictionary written
    /// directly into the resources instead of referenced.
    xref: i32,
    /// Xref of the `/SMask` (or `/Mask`) stream, 0 if none (PyMuPDF `smask`).
    smask: i32 = 0,
    /// `/Width` as stored in the image dictionary.
    width: i32,
    /// `/Height` as stored in the image dictionary.
    height: i32,
    /// `/BitsPerComponent` as stored (0 if absent, e.g. JPX).
    bpc: i32,
    /// Components of the image colorspace (0 if absent or unloadable).
    /// Not part of PyMuPDF's tuple.
    components: i32,
    /// Colorspace name: `/ColorSpace` itself if it is a name, else the first
    /// element of the array ("ICCBased", "Indexed", ...). Empty if absent.
    colorspace: []const u8,
    /// Alternate colorspace of a Separation / DeviceN colorspace, else empty
    /// (PyMuPDF `alt. colorspace`).
    alt_colorspace: []const u8 = "",
    /// First (or only) `/Filter` name, empty if unfiltered.
    filter: []const u8,
    /// Key under which the image is listed in `/XObject` (PyMuPDF `name`).
    ref_name: []const u8,
    /// Xref of the Form XObject whose resources list the image, 0 if the page
    /// lists it directly (PyMuPDF `referencer`, the extra `full=True` field).
    referencer: i32 = 0,
};

/// `Page.getImages` implementation.
pub fn pageImages(page: *Page, allocator: std.mem.Allocator) Error![]ImageInfo {
    _ = page.doc.asPdf() orelse return Error.NotAPdf;
    const ctx = page.doc.ctx.ptr;
    const pdf_page = c.c.pdf_page_from_fz_page(ctx, page.ptr) orelse return Error.NotAPdf;
    try cancel.check(ctx);

    var entries: [*c]c.c.mupdf_shim_image_entry = null;
    const count = c.c.mupdf_shim_page_image_list(ctx, pdf_page, 1, &entries);
    if (count < 0) return Error.MupdfError;
    defer if (entries != null) c.c.mupdf_shim_free(ctx, entries);

    const n: usize = @intCast(count);
    const results = allocator.alloc(ImageInfo, n) catch return Error.OutOfMemory;
    for (results, 0..) |*r, i| {
        const e = entries[i];
        r.* = .{
            .xref = e.xref,
            .smask = e.smask,
            .width = e.width,
            .height = e.height,
            .bpc = e.bpc,
            .components = e.n_components,
            .colorspace = span(e.colorspace),
            .alt_colorspace = span(e.alt_colorspace),
            .filter = span(e.filter),
            .ref_name = span(e.name),
            .referencer = e.referencer,
        };
    }
    return results;
}

fn span(s: [*c]const u8) []const u8 {
    return if (s) |p| std.mem.span(p) else "";
}

/// An image file extracted from a PDF (PyMuPDF `doc.extract_image(xref)`).
/// Free with `deinit`.
pub const ExtractedImage = struct {
    /// The image file bytes (PyMuPDF `image`): the stored stream for JPEG,
    /// JPX and other standalone formats, else a PNG (or, for CMYK JPEG, a
    /// re-encoded JPEG) produced like PyMuPDF.
    image: []u8,
    /// File extension (PyMuPDF `ext`): "png", "jpeg", "jpx", ... Static.
    ext: []const u8,
    /// Width in pixels of the decoded image.
    width: i32,
    /// Height in pixels of the decoded image.
    height: i32,
    /// Number of colour components (PyMuPDF `colorspace`).
    colorspace: i32,
    /// Bits per component.
    bpc: i32,
    /// Horizontal resolution in DPI.
    xres: i32,
    /// Vertical resolution in DPI.
    yres: i32,
    /// Xref of the `/SMask` (or `/Mask`), 0 if none.
    smask: i32,
    /// Colorspace name (PyMuPDF `cs-name`), "None" for image masks.
    cs_name: []u8,

    /// Length of `image` (PyMuPDF `size`).
    pub fn size(self: ExtractedImage) usize {
        return self.image.len;
    }

    pub fn deinit(self: *ExtractedImage, allocator: std.mem.Allocator) void {
        allocator.free(self.image);
        allocator.free(self.cs_name);
        self.* = undefined;
    }
};

/// `Document.extractImage` implementation.
pub fn extractImage(doc: *Document, allocator: std.mem.Allocator, xref: i32) Error!ExtractedImage {
    const pdf_doc = doc.asPdf() orelse return Error.NotAPdf;
    const ctx = doc.ctx.ptr;
    // MuPDF has no cookie for decoding an image: one extraction cannot be
    // interrupted, but a loop over images stops here.
    try cancel.check(ctx);

    var out: c.c.mupdf_shim_extracted_image = undefined;
    switch (c.c.mupdf_shim_extract_image(ctx, pdf_doc, xref, &out)) {
        c.c.MUPDF_SHIM_EXTRACT_OK => {},
        c.c.MUPDF_SHIM_EXTRACT_BAD_XREF, c.c.MUPDF_SHIM_EXTRACT_NOT_IMAGE => return Error.InvalidArgument,
        else => return Error.MupdfError,
    }
    defer c.c.fz_drop_buffer(ctx, out.buffer);
    defer c.c.mupdf_shim_free(ctx, out.cs_name);

    var data_ptr: [*c]u8 = null;
    const len = c.c.fz_buffer_storage(ctx, out.buffer, &data_ptr);
    const image = allocator.alloc(u8, len) catch return Error.OutOfMemory;
    errdefer allocator.free(image);
    if (len > 0) @memcpy(image, data_ptr[0..len]);
    const cs_name = allocator.dupe(u8, span(out.cs_name)) catch return Error.OutOfMemory;

    return .{
        .image = image,
        .ext = span(out.ext),
        .width = out.width,
        .height = out.height,
        .colorspace = out.n,
        .bpc = out.bpc,
        .xres = out.xres,
        .yres = out.yres,
        .smask = out.smask,
        .cs_name = cs_name,
    };
}
