const std = @import("std");

// Defaults of -Dcjk-fonts and -Dhtml, see docs/BUILD_OPTIONS.md.
const default_cjk_fonts = true;
const default_html = true;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Zig enables UBSan for C code in Debug/ReleaseSafe builds. Upstream MuPDF
    // is not UBSan-clean: its XML pool allocator does misaligned accesses (any
    // SVG/XPS/CBZ open panics) and the rasterizer/lexer have signed overflows on
    // ordinary input. So UBSan is off for the vendored C code by default; Zig
    // code keeps its safety checks. `-Dsanitize-mupdf=true` turns it back on.
    const sanitize_mupdf = b.option(bool, "sanitize-mupdf", "Compile vendored MuPDF C code with UBSan (default: false)") orelse false;

    // Two parts of MuPDF that PyMuPDF ships and that change what text comes
    // out of some documents. docs/BUILD_OPTIONS.md has the measured cost of
    // each and the reasoning behind the defaults.
    //
    // cjk-fonts: bundle Droid Sans Fallback, the CJK font PyMuPDF bundles
    // (its TOFU_CJK_EXT build). Without it a CJK font that is not embedded in
    // the document cannot be loaded and its text is extracted as wrong
    // characters.
    //
    // html: MuPDF's HTML layout engine with HarfBuzz shaping, the Charis SIL
    // fonts and the hyphenation patterns. It opens EPUB, MOBI, FB2, HTML/XHTML,
    // TXT and Office documents, and gives rich-text form fields and
    // annotations without an appearance stream the appearance PyMuPDF gives
    // them.
    const cjk_fonts = b.option(bool, "cjk-fonts", "Bundle the Droid Sans Fallback CJK font, as PyMuPDF does (default: " ++ (if (default_cjk_fonts) "true" else "false") ++ ")") orelse default_cjk_fonts;
    const html = b.option(bool, "html", "Build MuPDF's HTML engine: EPUB/MOBI/FB2/HTML/TXT/Office input and rich text in forms (default: " ++ (if (default_html) "true" else "false") ++ ")") orelse default_html;

    // Fixes to the vendored MuPDF carried as patches/mupdf/*.patch until they
    // are released upstream (see patches/README.md). Off only to reproduce an
    // upstream bug: an unpatched build hangs on tests/fixtures/malformed_xps_closepath_loop.xps.
    const mupdf_patches = b.option(bool, "mupdf-patches", "Apply patches/mupdf/*.patch to the vendored MuPDF (default: true)") orelse true;

    const build_options = b.addOptions();
    build_options.addOption(bool, "mupdf_patches", mupdf_patches);
    build_options.addOption(bool, "cjk_fonts", cjk_fonts);
    build_options.addOption(bool, "html", html);

    // Path to vendored MuPDF
    const mupdf_path: std.Build.LazyPath = b.path(".context/mupdf");

    // ============================================
    // Create a module for the MuPDF C library
    // ============================================
    const mupdf_c_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_c = if (sanitize_mupdf) .full else .off,
    });

    // ============================================
    // Common include paths for MuPDF
    // ============================================
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/include"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/scripts/freetype"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/scripts/libjpeg"));

    // Thirdparty include paths
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/zlib"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/freetype/include"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/libjpeg"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/harfbuzz/src"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/openjpeg/src/lib/openjp2"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/jbig2dec"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/lcms2/include"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/gumbo-parser/src"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/brotli/c/include"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/mujs"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/extract/include"));
    mupdf_c_module.addIncludePath(b.path(".context/mupdf/thirdparty/extract/src"));

    // ============================================
    // ZLIB sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "thirdparty/zlib/adler32.c",
            "thirdparty/zlib/compress.c",
            "thirdparty/zlib/crc32.c",
            "thirdparty/zlib/deflate.c",
            "thirdparty/zlib/inffast.c",
            "thirdparty/zlib/inflate.c",
            "thirdparty/zlib/inftrees.c",
            "thirdparty/zlib/trees.c",
            "thirdparty/zlib/uncompr.c",
            "thirdparty/zlib/zutil.c",
        },
        .flags = &.{
            "-fno-strict-aliasing",
            "-fPIC",
            "-DNDEBUG",
            "-w",
            "-DHAVE_UNISTD_H",
            "-DHAVE_STDARG_H",
        },
    });

    // ============================================
    // FREETYPE sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "thirdparty/freetype/src/base/ftbase.c",
            "thirdparty/freetype/src/base/ftbbox.c",
            "thirdparty/freetype/src/base/ftbitmap.c",
            "thirdparty/freetype/src/base/ftdebug.c",
            "thirdparty/freetype/src/base/ftfstype.c",
            "thirdparty/freetype/src/base/ftgasp.c",
            "thirdparty/freetype/src/base/ftglyph.c",
            "thirdparty/freetype/src/base/ftinit.c",
            "thirdparty/freetype/src/base/ftstroke.c",
            "thirdparty/freetype/src/base/ftsynth.c",
            "thirdparty/freetype/src/base/ftsystem.c",
            "thirdparty/freetype/src/base/fttype1.c",
            "thirdparty/freetype/src/cff/cff.c",
            "thirdparty/freetype/src/cid/type1cid.c",
            "thirdparty/freetype/src/psaux/psaux.c",
            "thirdparty/freetype/src/pshinter/pshinter.c",
            "thirdparty/freetype/src/psnames/psnames.c",
            "thirdparty/freetype/src/raster/raster.c",
            "thirdparty/freetype/src/sfnt/sfnt.c",
            "thirdparty/freetype/src/smooth/smooth.c",
            "thirdparty/freetype/src/truetype/truetype.c",
            "thirdparty/freetype/src/type1/type1.c",
        },
        .flags = &.{
            "-fno-strict-aliasing",
            "-fPIC",
            "-DNDEBUG",
            "-w",
            "-DFT_CONFIG_MODULES_H=\"slimftmodules.h\"",
            "-DFT_CONFIG_OPTIONS_H=\"slimftoptions.h\"",
            "-DFT2_BUILD_LIBRARY",
        },
    });

    // ============================================
    // LIBJPEG sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "thirdparty/libjpeg/jaricom.c",
            "thirdparty/libjpeg/jcapimin.c",
            "thirdparty/libjpeg/jcapistd.c",
            "thirdparty/libjpeg/jcarith.c",
            "thirdparty/libjpeg/jccoefct.c",
            "thirdparty/libjpeg/jccolor.c",
            "thirdparty/libjpeg/jcdctmgr.c",
            "thirdparty/libjpeg/jchuff.c",
            "thirdparty/libjpeg/jcinit.c",
            "thirdparty/libjpeg/jcmainct.c",
            "thirdparty/libjpeg/jcmarker.c",
            "thirdparty/libjpeg/jcmaster.c",
            "thirdparty/libjpeg/jcomapi.c",
            "thirdparty/libjpeg/jcparam.c",
            "thirdparty/libjpeg/jcprepct.c",
            "thirdparty/libjpeg/jcsample.c",
            "thirdparty/libjpeg/jdapimin.c",
            "thirdparty/libjpeg/jdapistd.c",
            "thirdparty/libjpeg/jdarith.c",
            "thirdparty/libjpeg/jdatadst.c",
            "thirdparty/libjpeg/jdatasrc.c",
            "thirdparty/libjpeg/jdcoefct.c",
            "thirdparty/libjpeg/jdcolor.c",
            "thirdparty/libjpeg/jddctmgr.c",
            "thirdparty/libjpeg/jdhuff.c",
            "thirdparty/libjpeg/jdinput.c",
            "thirdparty/libjpeg/jdmainct.c",
            "thirdparty/libjpeg/jdmarker.c",
            "thirdparty/libjpeg/jdmaster.c",
            "thirdparty/libjpeg/jdmerge.c",
            "thirdparty/libjpeg/jdpostct.c",
            "thirdparty/libjpeg/jdsample.c",
            "thirdparty/libjpeg/jdtrans.c",
            "thirdparty/libjpeg/jerror.c",
            "thirdparty/libjpeg/jfdctflt.c",
            "thirdparty/libjpeg/jfdctfst.c",
            "thirdparty/libjpeg/jfdctint.c",
            "thirdparty/libjpeg/jidctflt.c",
            "thirdparty/libjpeg/jidctfst.c",
            "thirdparty/libjpeg/jidctint.c",
            "thirdparty/libjpeg/jmemmgr.c",
            "thirdparty/libjpeg/jquant1.c",
            "thirdparty/libjpeg/jquant2.c",
            "thirdparty/libjpeg/jutils.c",
        },
        .flags = &.{
            "-fno-strict-aliasing",
            "-fPIC",
            "-DNDEBUG",
            "-w",
        },
    });

    // ============================================
    // OPENJPEG sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "thirdparty/openjpeg/src/lib/openjp2/bio.c",
            "thirdparty/openjpeg/src/lib/openjp2/cio.c",
            "thirdparty/openjpeg/src/lib/openjp2/dwt.c",
            "thirdparty/openjpeg/src/lib/openjp2/event.c",
            "thirdparty/openjpeg/src/lib/openjp2/function_list.c",
            "thirdparty/openjpeg/src/lib/openjp2/ht_dec.c",
            "thirdparty/openjpeg/src/lib/openjp2/image.c",
            "thirdparty/openjpeg/src/lib/openjp2/invert.c",
            "thirdparty/openjpeg/src/lib/openjp2/j2k.c",
            "thirdparty/openjpeg/src/lib/openjp2/jp2.c",
            "thirdparty/openjpeg/src/lib/openjp2/mct.c",
            "thirdparty/openjpeg/src/lib/openjp2/mqc.c",
            "thirdparty/openjpeg/src/lib/openjp2/openjpeg.c",
            "thirdparty/openjpeg/src/lib/openjp2/pi.c",
            "thirdparty/openjpeg/src/lib/openjp2/sparse_array.c",
            "thirdparty/openjpeg/src/lib/openjp2/t1.c",
            "thirdparty/openjpeg/src/lib/openjp2/t2.c",
            "thirdparty/openjpeg/src/lib/openjp2/tcd.c",
            "thirdparty/openjpeg/src/lib/openjp2/tgt.c",
            "thirdparty/openjpeg/src/lib/openjp2/thread.c",
        },
        .flags = &.{
            "-fno-strict-aliasing",
            "-fPIC",
            "-DNDEBUG",
            "-w",
            "-DOPJ_STATIC",
            "-DOPJ_HAVE_INTTYPES_H",
            "-DOPJ_HAVE_STDINT_H",
            "-DMUTEX_pthread=0",
        },
    });

    // ============================================
    // JBIG2DEC sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "thirdparty/jbig2dec/jbig2.c",
            "thirdparty/jbig2dec/jbig2_arith.c",
            "thirdparty/jbig2dec/jbig2_arith_iaid.c",
            "thirdparty/jbig2dec/jbig2_arith_int.c",
            "thirdparty/jbig2dec/jbig2_generic.c",
            "thirdparty/jbig2dec/jbig2_halftone.c",
            "thirdparty/jbig2dec/jbig2_huffman.c",
            "thirdparty/jbig2dec/jbig2_hufftab.c",
            "thirdparty/jbig2dec/jbig2_image.c",
            "thirdparty/jbig2dec/jbig2_mmr.c",
            "thirdparty/jbig2dec/jbig2_page.c",
            "thirdparty/jbig2dec/jbig2_refinement.c",
            "thirdparty/jbig2dec/jbig2_segment.c",
            "thirdparty/jbig2dec/jbig2_symbol_dict.c",
            "thirdparty/jbig2dec/jbig2_text.c",
        },
        .flags = &.{
            "-fno-strict-aliasing",
            "-fPIC",
            "-DNDEBUG",
            "-w",
            "-DHAVE_STDINT_H",
            "-DJBIG_EXTERNAL_MEMENTO_H=\"mupdf/memento.h\"",
        },
    });

    // ============================================
    // LCMS2 sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "thirdparty/lcms2/src/cmsalpha.c",
            "thirdparty/lcms2/src/cmscam02.c",
            "thirdparty/lcms2/src/cmscgats.c",
            "thirdparty/lcms2/src/cmscnvrt.c",
            "thirdparty/lcms2/src/cmserr.c",
            "thirdparty/lcms2/src/cmsgamma.c",
            "thirdparty/lcms2/src/cmsgmt.c",
            "thirdparty/lcms2/src/cmshalf.c",
            "thirdparty/lcms2/src/cmsintrp.c",
            "thirdparty/lcms2/src/cmsio0.c",
            "thirdparty/lcms2/src/cmsio1.c",
            "thirdparty/lcms2/src/cmslut.c",
            "thirdparty/lcms2/src/cmsmd5.c",
            "thirdparty/lcms2/src/cmsmtrx.c",
            "thirdparty/lcms2/src/cmsnamed.c",
            "thirdparty/lcms2/src/cmsopt.c",
            "thirdparty/lcms2/src/cmspack.c",
            "thirdparty/lcms2/src/cmspcs.c",
            "thirdparty/lcms2/src/cmsplugin.c",
            "thirdparty/lcms2/src/cmsps2.c",
            "thirdparty/lcms2/src/cmssamp.c",
            "thirdparty/lcms2/src/cmssm.c",
            "thirdparty/lcms2/src/cmstypes.c",
            "thirdparty/lcms2/src/cmsvirt.c",
            "thirdparty/lcms2/src/cmswtpnt.c",
            "thirdparty/lcms2/src/cmsxform.c",
        },
        .flags = &.{
            "-fno-strict-aliasing",
            "-fPIC",
            "-DNDEBUG",
            "-w",
            "-DHAVE_LCMS2MT",
            "-DLCMS2MT_PREFIX=lcms2mt_",
        },
    });

    // ============================================
    // GUMBO sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "thirdparty/gumbo-parser/src/attribute.c",
            "thirdparty/gumbo-parser/src/char_ref.c",
            "thirdparty/gumbo-parser/src/error.c",
            "thirdparty/gumbo-parser/src/parser.c",
            "thirdparty/gumbo-parser/src/string_buffer.c",
            "thirdparty/gumbo-parser/src/string_piece.c",
            "thirdparty/gumbo-parser/src/tag.c",
            "thirdparty/gumbo-parser/src/tokenizer.c",
            "thirdparty/gumbo-parser/src/utf8.c",
            "thirdparty/gumbo-parser/src/util.c",
            "thirdparty/gumbo-parser/src/vector.c",
        },
        .flags = &.{
            "-fno-strict-aliasing",
            "-fPIC",
            "-DNDEBUG",
            "-w",
            "-std=c99",
        },
    });

    // ============================================
    // BROTLI sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "thirdparty/brotli/c/common/constants.c",
            "thirdparty/brotli/c/common/context.c",
            "thirdparty/brotli/c/common/dictionary.c",
            "thirdparty/brotli/c/common/platform.c",
            "thirdparty/brotli/c/common/shared_dictionary.c",
            "thirdparty/brotli/c/common/transform.c",
            "thirdparty/brotli/c/dec/bit_reader.c",
            "thirdparty/brotli/c/dec/decode.c",
            "thirdparty/brotli/c/dec/huffman.c",
            "thirdparty/brotli/c/dec/prefix.c",
            "thirdparty/brotli/c/dec/state.c",
            "thirdparty/brotli/c/dec/static_init.c",
            "thirdparty/brotli/c/enc/backward_references.c",
            "thirdparty/brotli/c/enc/backward_references_hq.c",
            "thirdparty/brotli/c/enc/bit_cost.c",
            "thirdparty/brotli/c/enc/block_splitter.c",
            "thirdparty/brotli/c/enc/brotli_bit_stream.c",
            "thirdparty/brotli/c/enc/cluster.c",
            "thirdparty/brotli/c/enc/command.c",
            "thirdparty/brotli/c/enc/compound_dictionary.c",
            "thirdparty/brotli/c/enc/compress_fragment.c",
            "thirdparty/brotli/c/enc/compress_fragment_two_pass.c",
            "thirdparty/brotli/c/enc/dictionary_hash.c",
            "thirdparty/brotli/c/enc/encode.c",
            "thirdparty/brotli/c/enc/encoder_dict.c",
            "thirdparty/brotli/c/enc/entropy_encode.c",
            "thirdparty/brotli/c/enc/fast_log.c",
            "thirdparty/brotli/c/enc/histogram.c",
            "thirdparty/brotli/c/enc/literal_cost.c",
            "thirdparty/brotli/c/enc/memory.c",
            "thirdparty/brotli/c/enc/metablock.c",
            "thirdparty/brotli/c/enc/static_dict.c",
            "thirdparty/brotli/c/enc/static_dict_lut.c",
            "thirdparty/brotli/c/enc/static_init.c",
            "thirdparty/brotli/c/enc/utf8_util.c",
        },
        .flags = &.{
            "-fno-strict-aliasing",
            "-fPIC",
            "-DNDEBUG",
            "-w",
        },
    });

    // ============================================
    // MUJS sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "thirdparty/mujs/one.c",
        },
        .flags = &.{
            "-fno-strict-aliasing",
            "-fPIC",
            "-DNDEBUG",
            "-w",
        },
    });

    // ============================================
    // EXTRACT sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "thirdparty/extract/src/alloc.c",
            "thirdparty/extract/src/astring.c",
            "thirdparty/extract/src/boxer.c",
            "thirdparty/extract/src/buffer.c",
            "thirdparty/extract/src/document.c",
            "thirdparty/extract/src/docx.c",
            "thirdparty/extract/src/docx_template.c",
            "thirdparty/extract/src/extract.c",
            "thirdparty/extract/src/join.c",
            "thirdparty/extract/src/json.c",
            "thirdparty/extract/src/mem.c",
            "thirdparty/extract/src/html.c",
            "thirdparty/extract/src/odt.c",
            "thirdparty/extract/src/odt_template.c",
            "thirdparty/extract/src/outf.c",
            "thirdparty/extract/src/rect.c",
            "thirdparty/extract/src/sys.c",
            "thirdparty/extract/src/text.c",
            "thirdparty/extract/src/xml.c",
            "thirdparty/extract/src/zip.c",
        },
        .flags = &.{
            "-fno-strict-aliasing",
            "-fPIC",
            "-DNDEBUG",
            "-w",
        },
    });

    // ============================================
    // MuPDF Core C flags
    // ============================================
    var mupdf_cflags_list = std.ArrayListUnmanaged([]const u8){};
    mupdf_cflags_list.appendSlice(b.allocator, &.{
        "-fno-strict-aliasing",
        "-fPIC",
        "-DNDEBUG",
        "-w",
        "-DMEMENTO_MUPDF_HACKS",
        "-DHAVE_LCMS2MT",
        "-DLCMS2MT_PREFIX=lcms2mt_",
        // Markdown input needs cmark-gfm, which is not vendored.
        "-DFZ_ENABLE_MD=0",
        // Disable OCR (requires Tesseract/Leptonica)
        "-DFZ_ENABLE_OCR=0",
        // Disable JavaScript (we can enable MuJS later if needed)
        "-DFZ_ENABLE_JS=0",
    }) catch @panic("OOM");
    // Built-in fonts. The Base14 fonts (Helvetica, Courier, Times, ...) are
    // always there, from the generated C files in generated/fonts/. The Noto
    // fallback fonts for other scripts are never built in (TOFU_NOTO).
    mupdf_cflags_list.appendSlice(b.allocator, if (html) &.{
        // Keeps Charis SIL, the default font of the HTML engine.
        "-DTOFU_NOTO",
    } else &.{
        // Base14 only.
        "-DTOFU",
    }) catch @panic("OOM");
    mupdf_cflags_list.append(b.allocator, if (cjk_fonts)
        // Droid Sans Fallback without the larger "Full" and Source Han
        // fonts: the configuration PyMuPDF builds.
        "-DTOFU_CJK_EXT"
    else
        "-DTOFU_CJK") catch @panic("OOM");
    if (!html) {
        // Everything that needs the HTML engine (and with it HarfBuzz).
        mupdf_cflags_list.appendSlice(b.allocator, &.{
            "-DFZ_ENABLE_HTML=0",
            "-DFZ_ENABLE_EPUB=0",
            "-DFZ_ENABLE_MOBI=0",
            "-DFZ_ENABLE_FB2=0",
            "-DFZ_ENABLE_TXT=0",
            "-DFZ_ENABLE_OFFICE=0",
            "-DFZ_ENABLE_HYPHEN=0",
        }) catch @panic("OOM");
    }
    const mupdf_cflags: []const []const u8 = mupdf_cflags_list.items;

    // ============================================
    // MuPDF Core - FITZ sources
    // Note: Some files excluded that require optional dependencies:
    // - harfbuzz.c (added below with -Dhtml)
    // - leptonica-wrap.c (requires Leptonica for OCR)
    // - ocr-device.c (requires Tesseract for OCR)
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "source/fitz/archive.c",
            "source/fitz/barcode.c",
            "source/fitz/bbox-device.c",
            "source/fitz/bidi.c",
            "source/fitz/bidi-std.c",
            "source/fitz/bitmap.c",
            "source/fitz/brotli.c",
            "source/fitz/buffer.c",
            "source/fitz/color-fast.c",
            "source/fitz/color-icc-create.c",
            "source/fitz/color-lcms.c",
            "source/fitz/colorspace.c",
            "source/fitz/compress.c",
            "source/fitz/compressed-buffer.c",
            "source/fitz/context.c",
            "source/fitz/crypt-aes.c",
            "source/fitz/crypt-arc4.c",
            "source/fitz/crypt-chacha20.c",
            "source/fitz/crypt-md5.c",
            "source/fitz/crypt-sha2.c",
            "source/fitz/cull-device.c",
            "source/fitz/deskew.c",
            "source/fitz/device.c",
            "source/fitz/directory.c",
            "source/fitz/document.c",
            "source/fitz/document-all.c",
            "source/fitz/draw-affine.c",
            "source/fitz/draw-blend.c",
            "source/fitz/draw-device.c",
            "source/fitz/draw-edge.c",
            "source/fitz/draw-edgebuffer.c",
            "source/fitz/draw-glyph.c",
            "source/fitz/draw-mesh.c",
            "source/fitz/draw-paint.c",
            "source/fitz/draw-rasterize.c",
            "source/fitz/draw-scale-simple.c",
            "source/fitz/draw-unpack.c",
            "source/fitz/encode-basic.c",
            "source/fitz/encode-fax.c",
            "source/fitz/encode-jpx.c",
            "source/fitz/encodings.c",
            "source/fitz/error.c",
            "source/fitz/filter-basic.c",
            "source/fitz/filter-brotli.c",
            "source/fitz/filter-dct.c",
            "source/fitz/filter-fax.c",
            "source/fitz/filter-flate.c",
            "source/fitz/filter-jbig2.c",
            "source/fitz/filter-leech.c",
            "source/fitz/filter-lzw.c",
            "source/fitz/filter-predict.c",
            "source/fitz/filter-sgi.c",
            "source/fitz/filter-thunder.c",
            "source/fitz/font.c",
            "source/fitz/ftoa.c",
            "source/fitz/geometry.c",
            "source/fitz/getopt.c",
            "source/fitz/glyph.c",
            "source/fitz/glyphbox.c",
            "source/fitz/gz-doc.c",
            "source/fitz/halftone.c",
            "source/fitz/hash.c",
            "source/fitz/heap.c",
            "source/fitz/hyphen.c",
            "source/fitz/image.c",
            "source/fitz/jmemcust.c",
            "source/fitz/json.c",
            "source/fitz/link.c",
            "source/fitz/list-device.c",
            "source/fitz/load-bmp.c",
            "source/fitz/load-gif.c",
            "source/fitz/load-jbig2.c",
            "source/fitz/load-jpeg.c",
            "source/fitz/load-jpx.c",
            "source/fitz/load-jxr.c",
            "source/fitz/load-png.c",
            "source/fitz/load-pnm.c",
            "source/fitz/load-psd.c",
            "source/fitz/load-tiff.c",
            "source/fitz/log.c",
            "source/fitz/memento.c",
            "source/fitz/memory.c",
            "source/fitz/noto.c",
            "source/fitz/options.c",
            "source/fitz/outline.c",
            "source/fitz/output.c",
            "source/fitz/output-cbz.c",
            "source/fitz/output-csv.c",
            "source/fitz/output-docx.c",
            "source/fitz/output-jpeg.c",
            "source/fitz/output-pcl.c",
            "source/fitz/output-pclm.c",
            "source/fitz/output-pdfocr.c",
            "source/fitz/output-png.c",
            "source/fitz/output-pnm.c",
            "source/fitz/output-ps.c",
            "source/fitz/output-psd.c",
            "source/fitz/output-pwg.c",
            "source/fitz/output-svg.c",
            "source/fitz/path.c",
            "source/fitz/pixmap.c",
            "source/fitz/pool.c",
            "source/fitz/printf.c",
            "source/fitz/random.c",
            "source/fitz/regexp.c",
            "source/fitz/separation.c",
            "source/fitz/shade.c",
            "source/fitz/skew.c",
            "source/fitz/stext-boxer.c",
            "source/fitz/stext-classify.c",
            "source/fitz/stext-device.c",
            "source/fitz/stext-iterator.c",
            "source/fitz/stext-output.c",
            "source/fitz/stext-para.c",
            "source/fitz/stext-raft.c",
            "source/fitz/stext-search.c",
            "source/fitz/stext-table.c",
            "source/fitz/store.c",
            "source/fitz/stream-open.c",
            "source/fitz/stream-read.c",
            "source/fitz/string.c",
            "source/fitz/strtof.c",
            "source/fitz/subset-cff.c",
            "source/fitz/subset-ttf.c",
            "source/fitz/svg-device.c",
            "source/fitz/test-device.c",
            "source/fitz/text.c",
            "source/fitz/text-decoder.c",
            "source/fitz/time.c",
            "source/fitz/trace-device.c",
            "source/fitz/track-usage.c",
            "source/fitz/transition.c",
            "source/fitz/tree.c",
            "source/fitz/ucdn.c",
            "source/fitz/uncfb.c",
            "source/fitz/unlibarchive.c",
            "source/fitz/untar.c",
            "source/fitz/unzip.c",
            "source/fitz/util.c",
            "source/fitz/warp.c",
            "source/fitz/writer.c",
            "source/fitz/xml.c",
            "source/fitz/xml-write.c",
            "source/fitz/xmltext-device.c",
            "source/fitz/zip.c",
        },
        .flags = mupdf_cflags,
    });

    // ============================================
    // Base14 font data (generated from URW CFF fonts)
    // These provide Helvetica, Courier, Times, Symbol, etc.
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .files = &.{
            "generated/fonts/Dingbats_cff.c",
            "generated/fonts/NimbusMonoPS_Bold_cff.c",
            "generated/fonts/NimbusMonoPS_BoldItalic_cff.c",
            "generated/fonts/NimbusMonoPS_Italic_cff.c",
            "generated/fonts/NimbusMonoPS_Regular_cff.c",
            "generated/fonts/NimbusRoman_Bold_cff.c",
            "generated/fonts/NimbusRoman_BoldItalic_cff.c",
            "generated/fonts/NimbusRoman_Italic_cff.c",
            "generated/fonts/NimbusRoman_Regular_cff.c",
            "generated/fonts/NimbusSans_Bold_cff.c",
            "generated/fonts/NimbusSans_BoldItalic_cff.c",
            "generated/fonts/NimbusSans_Italic_cff.c",
            "generated/fonts/NimbusSans_Regular_cff.c",
            "generated/fonts/StandardSymbolsPS_cff.c",
        },
        .flags = &.{ "-w" },
    });

    // ============================================
    // MuPDF PDF sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "source/pdf/pdf-af.c",
            "source/pdf/pdf-annot.c",
            "source/pdf/pdf-appearance.c",
            "source/pdf/pdf-clean.c",
            "source/pdf/pdf-clean-file.c",
            "source/pdf/pdf-cmap.c",
            "source/pdf/pdf-cmap-load.c",
            "source/pdf/pdf-cmap-parse.c",
            "source/pdf/pdf-colorspace.c",
            "source/pdf/pdf-crypt.c",
            "source/pdf/pdf-device.c",
            "source/pdf/pdf-event.c",
            "source/pdf/pdf-font.c",
            "source/pdf/pdf-font-add.c",
            "source/pdf/pdf-form.c",
            "source/pdf/pdf-function.c",
            "source/pdf/pdf-graft.c",
            "source/pdf/pdf-image.c",
            "source/pdf/pdf-image-rewriter.c",
            "source/pdf/pdf-interpret.c",
            "source/pdf/pdf-js.c",
            "source/pdf/pdf-label.c",
            "source/pdf/pdf-layer.c",
            "source/pdf/pdf-layout.c",
            "source/pdf/pdf-lex.c",
            "source/pdf/pdf-link.c",
            "source/pdf/pdf-metrics.c",
            "source/pdf/pdf-nametree.c",
            "source/pdf/pdf-object.c",
            "source/pdf/pdf-op-buffer.c",
            "source/pdf/pdf-op-color.c",
            "source/pdf/pdf-op-filter.c",
            "source/pdf/pdf-op-run.c",
            "source/pdf/pdf-op-vectorize.c",
            "source/pdf/pdf-outline.c",
            "source/pdf/pdf-page.c",
            "source/pdf/pdf-parse.c",
            "source/pdf/pdf-pattern.c",
            "source/pdf/pdf-recolor.c",
            "source/pdf/pdf-repair.c",
            "source/pdf/pdf-resources.c",
            "source/pdf/pdf-run.c",
            "source/pdf/pdf-shade.c",
            "source/pdf/pdf-shade-recolor.c",
            "source/pdf/pdf-signature.c",
            "source/pdf/pdf-store.c",
            "source/pdf/pdf-stream.c",
            "source/pdf/pdf-struct.c",
            "source/pdf/pdf-subset.c",
            "source/pdf/pdf-type3.c",
            "source/pdf/pdf-unicode.c",
            "source/pdf/pdf-util.c",
            "source/pdf/pdf-write.c",
            "source/pdf/pdf-xobject.c",
            "source/pdf/pdf-xref.c",
            "source/pdf/pdf-zugferd.c",
        },
        .flags = mupdf_cflags,
    });

    // ============================================
    // MuPDF XPS sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "source/xps/xps-common.c",
            "source/xps/xps-doc.c",
            "source/xps/xps-image.c",
            "source/xps/xps-link.c",
            "source/xps/xps-outline.c",
            "source/xps/xps-resource.c",
            "source/xps/xps-util.c",
            "source/xps/xps-zip.c",
        },
        .flags = mupdf_cflags,
    });
    // Files that carry patches (patches/README.md), each replacing its entry
    // in the source lists above. XPS: infinite loops on a number after
    // closepath and on unparsable glyph indices, unbounded gradient repeat and
    // tile counts. Stroker (all formats): dashing huge or squashed segments,
    // round joins and caps of huge width.
    addPatchedMupdfSource(b, mupdf_c_module, mupdf_patches, "source/xps/xps-path.c", &.{"0001-xps-closepath-number-infinite-loop.patch"}, mupdf_cflags);
    addPatchedMupdfSource(b, mupdf_c_module, mupdf_patches, "source/xps/xps-glyphs.c", &.{"0002-xps-glyph-indices-infinite-loop.patch"}, mupdf_cflags);
    addPatchedMupdfSource(b, mupdf_c_module, mupdf_patches, "source/xps/xps-gradient.c", &.{"0003-xps-gradient-unbounded-repeats.patch"}, mupdf_cflags);
    addPatchedMupdfSource(b, mupdf_c_module, mupdf_patches, "source/xps/xps-tile.c", &.{"0004-xps-tile-grid-overflow.patch"}, mupdf_cflags);
    addPatchedMupdfSource(b, mupdf_c_module, mupdf_patches, "source/fitz/draw-path.c", &.{ "0005-stroke-dash-huge-lengths.patch", "0006-stroke-round-arc-segment-cap.patch" }, mupdf_cflags);

    // ============================================
    // MuPDF SVG sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "source/svg/svg-color.c",
            "source/svg/svg-doc.c",
            "source/svg/svg-parse.c",
            "source/svg/svg-run.c",
        },
        .flags = mupdf_cflags,
    });

    // ============================================
    // HTML engine (-Dhtml): layout, the formats built on it, HarfBuzz
    // ============================================
    if (html) {
        mupdf_c_module.addCSourceFiles(.{
            .root = mupdf_path,
            .files = &.{
                "source/fitz/harfbuzz.c",
                "source/html/css-apply.c",
                "source/html/css-parse.c",
                "source/html/epub-doc.c",
                "source/html/html-doc.c",
                "source/html/html-font.c",
                "source/html/html-layout.c",
                "source/html/html-outline.c",
                "source/html/html-parse.c",
                "source/html/mobi.c",
                "source/html/office.c",
                "source/html/story-writer.c",
                "source/html/txt.c",
                "source/html/xml-dom.c",
            },
            .flags = mupdf_cflags,
        });

        // HarfBuzz is C++, built the way MuPDF's own makefile builds it: no
        // exceptions, no RTTI, its allocations routed to the MuPDF context.
        // It uses nothing from the C++ runtime; libc++ is needed for headers.
        mupdf_c_module.link_libcpp = true;
        mupdf_c_module.addCSourceFiles(.{
            .root = mupdf_path,
            .files = &.{
                "thirdparty/harfbuzz/src/graph/gsubgpos-context.cc",
                "thirdparty/harfbuzz/src/hb-aat-layout.cc",
                "thirdparty/harfbuzz/src/hb-aat-map.cc",
                "thirdparty/harfbuzz/src/hb-blob.cc",
                "thirdparty/harfbuzz/src/hb-buffer.cc",
                "thirdparty/harfbuzz/src/hb-buffer-verify.cc",
                "thirdparty/harfbuzz/src/hb-buffer-serialize.cc",
                "thirdparty/harfbuzz/src/hb-common.cc",
                "thirdparty/harfbuzz/src/hb-draw.cc",
                "thirdparty/harfbuzz/src/hb-face.cc",
                "thirdparty/harfbuzz/src/hb-face-builder.cc",
                "thirdparty/harfbuzz/src/hb-fallback-shape.cc",
                "thirdparty/harfbuzz/src/hb-font.cc",
                "thirdparty/harfbuzz/src/hb-ft.cc",
                "thirdparty/harfbuzz/src/hb-map.cc",
                "thirdparty/harfbuzz/src/hb-number.cc",
                "thirdparty/harfbuzz/src/hb-ot-cff1-table.cc",
                "thirdparty/harfbuzz/src/hb-ot-cff2-table.cc",
                "thirdparty/harfbuzz/src/hb-ot-color.cc",
                "thirdparty/harfbuzz/src/hb-ot-face.cc",
                "thirdparty/harfbuzz/src/hb-ot-font.cc",
                "thirdparty/harfbuzz/src/hb-ot-layout.cc",
                "thirdparty/harfbuzz/src/hb-ot-map.cc",
                "thirdparty/harfbuzz/src/hb-ot-math.cc",
                "thirdparty/harfbuzz/src/hb-ot-meta.cc",
                "thirdparty/harfbuzz/src/hb-ot-metrics.cc",
                "thirdparty/harfbuzz/src/hb-ot-name.cc",
                "thirdparty/harfbuzz/src/hb-ot-shape.cc",
                "thirdparty/harfbuzz/src/hb-ot-shape-fallback.cc",
                "thirdparty/harfbuzz/src/hb-ot-shape-normalize.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-arabic.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-default.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-hangul.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-hebrew.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-indic.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-indic-table.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-khmer.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-myanmar.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-syllabic.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-thai.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-use.cc",
                "thirdparty/harfbuzz/src/hb-ot-shaper-vowel-constraints.cc",
                "thirdparty/harfbuzz/src/hb-ot-tag.cc",
                "thirdparty/harfbuzz/src/hb-ot-var.cc",
                "thirdparty/harfbuzz/src/hb-outline.cc",
                "thirdparty/harfbuzz/src/hb-paint.cc",
                "thirdparty/harfbuzz/src/hb-paint-bounded.cc",
                "thirdparty/harfbuzz/src/hb-paint-extents.cc",
                "thirdparty/harfbuzz/src/hb-set.cc",
                "thirdparty/harfbuzz/src/hb-shape.cc",
                "thirdparty/harfbuzz/src/hb-shape-plan.cc",
                "thirdparty/harfbuzz/src/hb-shaper.cc",
                "thirdparty/harfbuzz/src/hb-static.cc",
                "thirdparty/harfbuzz/src/hb-subset.cc",
                "thirdparty/harfbuzz/src/hb-subset-cff1.cc",
                "thirdparty/harfbuzz/src/hb-subset-cff2.cc",
                "thirdparty/harfbuzz/src/hb-subset-cff-common.cc",
                "thirdparty/harfbuzz/src/hb-subset-input.cc",
                "thirdparty/harfbuzz/src/hb-subset-instancer-iup.cc",
                "thirdparty/harfbuzz/src/hb-subset-instancer-solver.cc",
                "thirdparty/harfbuzz/src/hb-subset-plan.cc",
                "thirdparty/harfbuzz/src/hb-subset-plan-layout.cc",
                "thirdparty/harfbuzz/src/hb-subset-plan-var.cc",
                "thirdparty/harfbuzz/src/hb-subset-table-cff.cc",
                "thirdparty/harfbuzz/src/hb-subset-table-color.cc",
                "thirdparty/harfbuzz/src/hb-subset-table-layout.cc",
                "thirdparty/harfbuzz/src/hb-subset-table-other.cc",
                "thirdparty/harfbuzz/src/hb-subset-table-var.cc",
                "thirdparty/harfbuzz/src/hb-ucd.cc",
                "thirdparty/harfbuzz/src/hb-unicode.cc",
                "thirdparty/harfbuzz/src/OT/Var/VARC/VARC.cc",
            },
            .flags = &.{
                b.fmt("-I{s}", .{b.pathFromRoot(".context/mupdf/include/mupdf")}),
                // HarfBuzz's debug info is five times the size of the rest
                // of the library together; keep it for Debug builds only.
                if (optimize == .Debug) "-g" else "-g0",
                "-fPIC",
                "-DNDEBUG",
                "-w",
                "-DFT_CONFIG_MODULES_H=\"slimftmodules.h\"",
                "-DFT_CONFIG_OPTIONS_H=\"slimftoptions.h\"",
                "-DHAVE_FALLBACK=1",
                "-DHAVE_FREETYPE",
                "-DHAVE_OT",
                "-DHAVE_ROUND",
                "-DHAVE_UCDN",
                "-DHB_NO_MT",
                "-DHB_NO_PRAGMA_GCC_DIAGNOSTIC",
                "-Dhb_malloc_impl=fz_hb_malloc",
                "-Dhb_calloc_impl=fz_hb_calloc",
                "-Dhb_free_impl=fz_hb_free",
                "-Dhb_realloc_impl=fz_hb_realloc",
                "-fno-exceptions",
                "-fno-rtti",
                "-fno-threadsafe-statics",
                "-fvisibility-inlines-hidden",
                "-std=gnu++11",
            },
        });
    }

    // ============================================
    // Font and hyphenation data taken straight from the MuPDF tree
    // (src/embedded_data.zig), so no generated C sources are checked in.
    // The data is read-only and only paged in when MuPDF reads it.
    // ============================================
    if (cjk_fonts or html) {
        const embedded_module = b.createModule(.{
            .root_source_file = b.path("src/embedded_data.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        });
        embedded_module.addOptions("build_options", build_options);
        const blobs = [_][2][]const u8{
            .{ "DroidSansFallback.ttf", "resources/fonts/droid/DroidSansFallback.ttf" },
            .{ "CharisSIL.cff", "resources/fonts/sil/CharisSIL.cff" },
            .{ "CharisSIL-Italic.cff", "resources/fonts/sil/CharisSIL-Italic.cff" },
            .{ "CharisSIL-Bold.cff", "resources/fonts/sil/CharisSIL-Bold.cff" },
            .{ "CharisSIL-BoldItalic.cff", "resources/fonts/sil/CharisSIL-BoldItalic.cff" },
            .{ "hyph-all.zip", "resources/hyphen/hyph-all.zip" },
        };
        for (blobs) |blob| {
            embedded_module.addAnonymousImport(blob[0], .{ .root_source_file = mupdf_path.path(b, blob[1]) });
        }
        mupdf_c_module.addObject(b.addObject(.{
            .name = "mupdf_embedded_data",
            .root_module = embedded_module,
        }));
    }

    // ============================================
    // MuPDF CBZ sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "source/cbz/mucbz.c",
            "source/cbz/muimg.c",
        },
        .flags = mupdf_cflags,
    });

    // ============================================
    // MuPDF Reflow sources
    // ============================================
    mupdf_c_module.addCSourceFiles(.{
        .root = mupdf_path,
        .files = &.{
            "source/reflow/reflow-doc.c",
        },
        .flags = mupdf_cflags,
    });

    // ============================================
    // Shim for Zig compatibility (handles C bitfields)
    // ============================================
    mupdf_c_module.addIncludePath(b.path("src")); // For mupdf_shim.h
    mupdf_c_module.addCSourceFiles(.{
        .root = b.path("."),
        .files = &.{
            "src/mupdf_shim.c",
            "src/mupdf_shim_parity.c",
            "src/mupdf_shim_drawings.c",
            "src/mupdf_shim_image_info.c",
            "src/mupdf_shim_images.c",
            "src/mupdf_shim_cancel.c",
        },
        .flags = mupdf_cflags,
    });

    // ============================================
    // Create the MuPDF static library
    // ============================================
    const mupdf_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "mupdf",
        .root_module = mupdf_c_module,
    });

    // Link libc for C code
    mupdf_lib.linkLibC();

    // Platform-specific libraries
    const resolved_target = target.result;
    if (resolved_target.os.tag == .linux) {
        mupdf_lib.linkSystemLibrary("m");
        mupdf_lib.linkSystemLibrary("pthread");
    }

    // Install the library
    b.installArtifact(mupdf_lib);

    // ============================================
    // Zig wrapper module (publicly exposed)
    // ============================================
    const mupdf_module = b.addModule("mupdf", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Add include paths for @cImport
    mupdf_module.addIncludePath(b.path("src")); // For mupdf_shim.h
    mupdf_module.addIncludePath(b.path(".context/mupdf/include"));

    // Link the MuPDF C library
    mupdf_module.linkLibrary(mupdf_lib);
    mupdf_module.addOptions("build_options", build_options);

    // ============================================
    // Tests
    // ============================================
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    test_module.addIncludePath(b.path("src")); // For mupdf_shim.h
    test_module.addIncludePath(b.path(".context/mupdf/include"));
    test_module.linkLibrary(mupdf_lib);
    test_module.addOptions("build_options", build_options);

    const lib_unit_tests = b.addTest(.{
        .root_module = test_module,
    });

    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_unit_tests.step);

    // ============================================
    // Example executable
    // ============================================
    const example_module = b.createModule(.{
        .root_source_file = b.path("examples/pdf_info.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Import the mupdf module
    example_module.addImport("mupdf", mupdf_module);

    const example_exe = b.addExecutable(.{
        .name = "pdf-info",
        .root_module = example_module,
    });

    b.installArtifact(example_exe);

    const run_example = b.addRunArtifact(example_exe);
    run_example.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_example.addArgs(args);
    }

    const run_step = b.step("run", "Run the pdf-info example");
    run_step.dependOn(&run_example.step);

    // ============================================
    // Server executable
    // ============================================
    const server_module = b.createModule(.{
        .root_source_file = b.path("examples/server.zig"),
        .target = target,
        .optimize = optimize,
    });

    server_module.addImport("mupdf", mupdf_module);

    const server_exe = b.addExecutable(.{
        .name = "mupdf-server",
        .root_module = server_module,
    });

    b.installArtifact(server_exe);

    const run_server = b.addRunArtifact(server_exe);
    run_server.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_server.addArgs(args);
    }

    const run_server_step = b.step("run-server", "Run the zig-mupdf HTTP server");
    run_server_step.dependOn(&run_server.step);

    // Server-internal unit tests (document cache, HTTP parsing) under `zig build test`.
    const server_tests = b.addTest(.{ .root_module = server_module });
    test_step.dependOn(&b.addRunArtifact(server_tests).step);

    // ============================================
    // Fuzz loop executable
    // ============================================
    const fuzz_module = b.createModule(.{
        .root_source_file = b.path("tests/fuzz.zig"),
        .target = target,
        .optimize = optimize,
    });

    fuzz_module.addImport("mupdf", mupdf_module);

    const fuzz_exe = b.addExecutable(.{
        .name = "mupdf-fuzz",
        .root_module = fuzz_module,
    });

    b.installArtifact(fuzz_exe);

    const run_fuzz = b.addRunArtifact(fuzz_exe);
    run_fuzz.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_fuzz.addArgs(args);
    }

    const fuzz_step = b.step("fuzz", "Run the mutation fuzz loop (args: iterations seed corpus_dir cancel_every)");
    fuzz_step.dependOn(&run_fuzz.step);

    // Cost of an idle CancelToken (benchmarks/cancel_overhead_bench.zig)
    const cancel_bench_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/cancel_overhead_bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    cancel_bench_module.addImport("mupdf", mupdf_module);
    const cancel_bench_exe = b.addExecutable(.{
        .name = "mupdf-cancel-bench",
        .root_module = cancel_bench_module,
    });
    b.installArtifact(cancel_bench_exe);
    const run_cancel_bench = b.addRunArtifact(cancel_bench_exe);
    run_cancel_bench.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cancel_bench.addArgs(args);
    const cancel_bench_step = b.step("bench-cancel", "Time page operations without, with and with an armed CancelToken (args: file [page] [rounds])");
    cancel_bench_step.dependOn(&run_cancel_bench.step);

    // Structure-aware XPS page fuzz loop (tests/fuzz_xps.zig)
    const fuzz_xps_module = b.createModule(.{
        .root_source_file = b.path("tests/fuzz_xps.zig"),
        .target = target,
        .optimize = optimize,
    });
    fuzz_xps_module.addImport("mupdf", mupdf_module);
    const fuzz_xps_exe = b.addExecutable(.{
        .name = "mupdf-fuzz-xps",
        .root_module = fuzz_xps_module,
    });
    b.installArtifact(fuzz_xps_exe);
    const run_fuzz_xps = b.addRunArtifact(fuzz_xps_exe);
    run_fuzz_xps.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_fuzz_xps.addArgs(args);
    const fuzz_xps_step = b.step("fuzz-xps", "Run the XPS page fuzz loop (args: iterations seed)");
    fuzz_xps_step.dependOn(&run_fuzz_xps.step);

    // ============================================
    // In-process engine benchmark
    // ============================================
    const bench_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/engine_bench.zig"),
        .target = target,
        .optimize = optimize,
    });

    bench_module.addImport("mupdf", mupdf_module);

    const bench_exe = b.addExecutable(.{
        .name = "mupdf-engine-bench",
        .root_module = bench_module,
    });

    b.installArtifact(bench_exe);

    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_bench.addArgs(args);
    }

    const bench_step = b.step("bench-engine", "Run the in-process engine benchmark (args: pdf iterations page)");
    bench_step.dependOn(&run_bench.step);

    // ============================================
    // Per-phase open/render benchmark (no PNG encode)
    // ============================================
    const or_bench_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/open_render_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    or_bench_module.addImport("mupdf", mupdf_module);

    const or_bench_exe = b.addExecutable(.{
        .name = "mupdf-open-render-bench",
        .root_module = or_bench_module,
    });
    b.installArtifact(or_bench_exe);

    const run_or_bench = b.addRunArtifact(or_bench_exe);
    run_or_bench.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_or_bench.addArgs(args);
    }

    const or_bench_step = b.step("bench-open-render", "Run the per-phase open/render benchmark (args: pdf iterations page scale [copy])");
    or_bench_step.dependOn(&run_or_bench.step);

    // ============================================
    // Whole-document batch benchmark (sequential vs parallel)
    // ============================================
    const batch_bench_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/batch_bench.zig"),
        .target = target,
        .optimize = optimize,
    });

    batch_bench_module.addImport("mupdf", mupdf_module);

    const batch_bench_exe = b.addExecutable(.{
        .name = "mupdf-batch-bench",
        .root_module = batch_bench_module,
    });

    b.installArtifact(batch_bench_exe);

    const run_batch_bench = b.addRunArtifact(batch_bench_exe);
    run_batch_bench.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_batch_bench.addArgs(args);
    }

    const batch_bench_step = b.step("bench-batch", "Run the whole-document batch benchmark (args: op pdf threads iterations)");
    batch_bench_step.dependOn(&run_batch_bench.step);

    // ============================================
    // Shared before/after benchmark (compiles against older commits too)
    // ============================================
    const ba_bench_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/before_after_bench.zig"),
        .target = target,
        .optimize = optimize,
    });

    ba_bench_module.addImport("mupdf", mupdf_module);

    const ba_bench_exe = b.addExecutable(.{
        .name = "mupdf-before-after-bench",
        .root_module = ba_bench_module,
    });

    b.installArtifact(ba_bench_exe);

    const run_ba_bench = b.addRunArtifact(ba_bench_exe);
    run_ba_bench.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_ba_bench.addArgs(args);
    }

    const ba_bench_step = b.step("bench-before-after", "Run the shared before/after benchmark (args: op pdf [--iters N ...])");
    ba_bench_step.dependOn(&run_ba_bench.step);

    // ============================================
    // hasDrawings / countDrawings parity + timing tool
    // ============================================
    const drawings_bench_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/drawings_bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    drawings_bench_module.addImport("mupdf", mupdf_module);

    const drawings_bench_exe = b.addExecutable(.{
        .name = "mupdf-drawings-bench",
        .root_module = drawings_bench_module,
    });
    b.installArtifact(drawings_bench_exe);

    const run_drawings_bench = b.addRunArtifact(drawings_bench_exe);
    run_drawings_bench.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_drawings_bench.addArgs(args);
    }

    const drawings_bench_step = b.step("bench-drawings", "List or time hasDrawings/countDrawings (args: list <file>... | time <file> <page> [iterations])");
    drawings_bench_step.dependOn(&run_drawings_bench.step);

    // ============================================
    // Image listing / extraction dump for scripts/image_parity.py
    // ============================================
    const image_dump_module = b.createModule(.{
        .root_source_file = b.path("scripts/image_parity_dump.zig"),
        .target = target,
        .optimize = optimize,
    });
    image_dump_module.addImport("mupdf", mupdf_module);
    const image_dump_exe = b.addExecutable(.{
        .name = "mupdf-image-parity-dump",
        .root_module = image_dump_module,
    });
    b.installArtifact(image_dump_exe);
    const run_image_dump = b.addRunArtifact(image_dump_exe);
    run_image_dump.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_image_dump.addArgs(args);
    const image_dump_step = b.step("image-parity-dump", "Dump getImages/extractImage results as JSON (args: out_dir pdf...)");
    image_dump_step.dependOn(&run_image_dump.step);

    // ============================================
    // Page.getImageInfo / countImages dump + timing (scripts/compare_image_info.py)
    // ============================================
    const image_info_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/image_info_dump.zig"),
        .target = target,
        .optimize = optimize,
    });
    image_info_module.addImport("mupdf", mupdf_module);

    const image_info_exe = b.addExecutable(.{
        .name = "mupdf-image-info",
        .root_module = image_info_module,
    });
    b.installArtifact(image_info_exe);

    const run_image_info = b.addRunArtifact(image_info_exe);
    run_image_info.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_image_info.addArgs(args);
    }

    const image_info_step = b.step("image-info", "Dump or time Page.getImageInfo/countImages (args: dump <file> [xrefs] | time <file> <iterations>)");
    image_info_step.dependOn(&run_image_info.step);

    // ============================================
    // Per-page text dump for scripts/text_parity.py (diff against PyMuPDF)
    // ============================================
    const text_dump_module = b.createModule(.{
        .root_source_file = b.path("scripts/text_parity_dump.zig"),
        .target = target,
        .optimize = optimize,
    });

    text_dump_module.addImport("mupdf", mupdf_module);

    const text_dump_exe = b.addExecutable(.{
        .name = "mupdf-text-parity-dump",
        .root_module = text_dump_module,
    });

    b.installArtifact(text_dump_exe);

    const run_text_dump = b.addRunArtifact(text_dump_exe);
    run_text_dump.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_text_dump.addArgs(args);
    }

    const text_dump_step = b.step("text-parity-dump", "Dump per-page plain text (args: out_dir [--mode=default|dehyphenate|plain|mupdf] [--password=PW] files)");
    text_dump_step.dependOn(&run_text_dump.step);

    // ============================================
    // Memory/timing probe for benchmarks/build_options_cost.py
    // ============================================
    const options_bench_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/build_options_bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    options_bench_module.addImport("mupdf", mupdf_module);

    const options_bench_exe = b.addExecutable(.{
        .name = "mupdf-build-options-bench",
        .root_module = options_bench_module,
    });
    b.installArtifact(options_bench_exe);
}

/// Compile one vendored MuPDF source file with patches from patches/mupdf
/// applied, in the order given. The submodule is never modified:
/// tools/apply_patch.zig writes the patched copy into the build cache, and
/// fails the build if a patch no longer applies. With `-Dmupdf-patches=false`
/// the upstream file is compiled as it is.
fn addPatchedMupdfSource(
    b: *std.Build,
    module: *std.Build.Module,
    apply: bool,
    comptime source: []const u8,
    patches: []const []const u8,
    flags: []const []const u8,
) void {
    var file = b.path(".context/mupdf/" ++ source);
    if (apply) {
        const tool = b.addExecutable(.{
            .name = "apply-patch",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/apply_patch.zig"),
                .target = b.graph.host,
            }),
        });
        for (patches) |patch| {
            const run = b.addRunArtifact(tool);
            run.addFileArg(file);
            run.addFileArg(b.path(b.fmt("patches/mupdf/{s}", .{patch})));
            file = run.addOutputFileArg(std.fs.path.basename(source));
        }
        // The patched copy lives in the cache, so its `#include "xps-imp.h"`
        // style includes need the original directory on the include path.
        module.addIncludePath(b.path(".context/mupdf/" ++ comptime std.fs.path.dirname(source).?));
    }
    module.addCSourceFile(.{ .file = file, .flags = flags });
}
