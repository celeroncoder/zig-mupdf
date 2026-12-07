//! # zig-mupdf
//!
//! A Zig wrapper for the MuPDF library, providing a safe and idiomatic API
//! for PDF processing and rendering.
//!
//! ## Quick Start
//!
//! ```zig
//! const mupdf = @import("mupdf");
//!
//! pub fn main() !void {
//!     // Initialize MuPDF context
//!     var ctx = try mupdf.Context.init();
//!     defer ctx.deinit();
//!
//!     // Open a PDF document
//!     var doc = try ctx.openDocument("document.pdf");
//!     defer doc.deinit();
//!
//!     // Get page count
//!     const page_count = doc.pageCount();
//!     std.debug.print("Document has {d} pages\n", .{page_count});
//!
//!     // Load and render a page
//!     var page = try doc.loadPage(0);
//!     defer page.deinit();
//!
//!     var pixmap = try page.toPixmap(2.0, 0.0); // 2x scale, no rotation
//!     defer pixmap.deinit();
//!
//!     try pixmap.savePng("page0.png");
//! }
//! ```
//!
//! ## Thread Safety
//!
//! A MuPDF context must not be used by two threads at once. For
//! multi-threaded applications, create a lock-enabled base context and
//! clone it for each thread (cloning a plain `Context.init()` context fails):
//!
//! ```zig
//! var main_ctx = try mupdf.Context.initThreadSafe();
//! defer main_ctx.deinit(); // after every clone has been deinit'ed
//!
//! // In each worker thread:
//! var thread_ctx = try main_ctx.clone();
//! defer thread_ctx.deinit();
//! ```
//!
//! ## Features
//!
//! - **Document Loading**: PDF, XPS, SVG, CBZ and image formats, plus EPUB,
//!   MOBI, FB2, HTML, TXT and Office unless built with `-Dhtml=false` (see
//!   README "Supported formats")
//! - **Rendering**: High-quality page rendering to pixmaps
//! - **Text Extraction**: Extract text with position information
//! - **Metadata**: Access document title, author, and other properties
//! - **PDF Specifics**: Low-level access to PDF structures
//!

const std = @import("std");

// Core types
pub const Context = @import("context.zig").Context;
pub const Document = @import("document.zig").Document;
pub const Page = @import("document.zig").Page;
pub const Pixmap = @import("document.zig").Pixmap;
pub const Rect = @import("document.zig").Rect;
pub const Matrix = @import("document.zig").Matrix;
pub const Link = @import("document.zig").Link;
pub const LinkIterator = @import("document.zig").LinkIterator;
pub const LinkList = @import("document.zig").LinkList;
pub const Quad = @import("document.zig").Quad;
pub const Point = @import("document.zig").Point;
pub const TextPage = @import("document.zig").TextPage;
pub const TextBlock = @import("document.zig").TextBlock;
pub const TextLine = @import("document.zig").TextLine;
pub const TextChar = @import("document.zig").TextChar;
pub const TextBlockIterator = @import("document.zig").TextBlockIterator;
pub const TextLineIterator = @import("document.zig").TextLineIterator;
pub const TextCharIterator = @import("document.zig").TextCharIterator;
pub const TextOptions = @import("document.zig").TextOptions;
pub const SearchHit = @import("document.zig").SearchHit;
pub const BlockType = @import("document.zig").BlockType;
pub const ImageInfo = @import("document.zig").ImageInfo;
pub const Image = @import("document.zig").Image;
pub const ExtractedImage = @import("document.zig").ExtractedImage;
pub const PageImageInfo = @import("image_info.zig").PageImageInfo;
pub const PageImageInfoList = @import("image_info.zig").PageImageInfoList;
pub const ImageInfoOptions = @import("image_info.zig").ImageInfoOptions;
pub const Annotation = @import("document.zig").Annotation;
pub const AnnotationType = @import("document.zig").AnnotationType;
pub const AnnotationIterator = @import("document.zig").AnnotationIterator;
pub const Color = @import("document.zig").Color;
pub const Outline = @import("document.zig").Outline;
pub const OutlineItem = @import("document.zig").OutlineItem;
pub const OutlineEntry = @import("document.zig").OutlineEntry;
pub const Widget = @import("document.zig").Widget;
pub const WidgetType = @import("document.zig").WidgetType;
pub const WidgetIterator = @import("document.zig").WidgetIterator;

// PyMuPDF-parity additions (see docs/FEATURE_PARITY.md)
pub const SaveOptions = @import("document.zig").SaveOptions;
pub const Encryption = @import("document.zig").Encryption;
pub const Permissions = @import("document.zig").Permissions;
pub const InsertPdfOptions = @import("document.zig").InsertPdfOptions;
pub const TocEntry = @import("document.zig").TocEntry;
pub const Colorspace = @import("document.zig").Colorspace;
pub const RenderOptions = @import("document.zig").RenderOptions;
pub const OpenOptions = @import("document.zig").OpenOptions;
pub const RedactOptions = @import("document.zig").RedactOptions;
pub const RedactImages = @import("document.zig").RedactImages;
pub const RedactLineArt = @import("document.zig").RedactLineArt;
pub const RedactText = @import("document.zig").RedactText;
pub const TextFormat = @import("document.zig").TextFormat;
pub const Font = @import("document.zig").Font;
pub const Word = @import("text_modes.zig").Word;
pub const WordList = @import("text_modes.zig").WordList;
pub const Block = @import("text_modes.zig").Block;
pub const BlockList = @import("text_modes.zig").BlockList;
pub const Span = @import("text_modes.zig").Span;
pub const SpanFlags = @import("text_modes.zig").SpanFlags;
pub const SpanIterator = @import("text_modes.zig").SpanIterator;
// Cancellation and deadlines for page operations (see cancel.zig)
pub const CancelToken = @import("cancel.zig").CancelToken;
pub const Watchdog = @import("cancel.zig").Watchdog;
// Parallel batch operations (multi-threaded text extraction / rendering)
pub const batch = @import("batch.zig");

/// How the bundled MuPDF was built (`zig build -Dcjk-fonts=... -Dhtml=...`):
/// `build_options.cjk_fonts`, `build_options.html` and
/// `build_options.mupdf_patches` (patches/README.md).
pub const build_options = @import("build_options");

/// Test support: a leak-checkable allocator for MuPDF's own allocations.
pub const testing = @import("testing.zig");

// Error handling
pub const Error = @import("error.zig").Error;
pub const formatError = @import("error.zig").format;

// Low-level C bindings (for advanced use)
pub const c = @import("c.zig");

// Re-export commonly used C types
pub const fz_context = c.c.fz_context;
pub const fz_document = c.c.fz_document;
pub const fz_page = c.c.fz_page;
pub const fz_pixmap = c.c.fz_pixmap;
pub const fz_matrix = c.c.fz_matrix;

// Tests
test {
    std.testing.refAllDecls(@This());
    _ = @import("context.zig");
    _ = @import("document.zig");
    _ = @import("error.zig");
    _ = @import("text_modes.zig");
    _ = @import("parity_test.zig");
    _ = @import("pymupdf_text_test.zig");
    _ = @import("drawings_test.zig");
    _ = @import("images_test.zig");
    _ = @import("password_test.zig");
    _ = @import("migration_guide_test.zig");
    _ = @import("batch.zig");
    _ = @import("image_info_test.zig");
    _ = @import("cancel_test.zig");
    _ = @import("testing.zig");
}
