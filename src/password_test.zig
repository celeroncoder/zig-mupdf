//! Regression tests for KHU-26: asking whether a document needs a password
//! must not break an authenticated document.
//!
//! MuPDF answers `fz_needs_password` by retrying the empty password, which
//! replaces the key from an earlier `fz_authenticate_password`; every stream
//! read after that decrypts to garbage. (PyMuPDF 2.2 has the same problem:
//! `doc.needs_pass` after `doc.authenticate()` breaks the document.)
//!
//! The fixtures come from scripts/repro/make_password_fixtures.py: the same
//! file (text plus the images of images_mixed.pdf) plain, AES-256 and RC4-128,
//! with identical xrefs.

const std = @import("std");
const testing = std.testing;
const Context = @import("context.zig").Context;
const Error = @import("error.zig").Error;
const document = @import("document.zig");
const Document = document.Document;

const plain_pdf = "tests/fixtures/password_plain.pdf";
const user_pw = "user-pw";
const owner_pw = "owner-pw";

const Fixture = struct { path: []const u8, encryption: []const u8 };
const encrypted_fixtures = [_]Fixture{
    .{ .path = "tests/fixtures/password_aes256.pdf", .encryption = "Standard V5 R6 256-bit AES" },
    .{ .path = "tests/fixtures/password_rc4.pdf", .encryption = "Standard V2 R3 128-bit RC4" },
};

/// The password getters, asked several times: none of them may change what
/// the document decrypts to.
fn expectState(doc: *Document, needs_password: bool, is_encrypted: bool) !void {
    for (0..3) |_| {
        try testing.expectEqual(needs_password, try doc.needsPassword());
        try testing.expectEqual(is_encrypted, doc.isEncrypted());
        try testing.expect(doc.hasEncryption());
    }
}

/// Text, rendering and raw images of every page of `doc` equal `plain`'s.
/// `doc`'s password state is queried between every read.
fn expectSameContent(plain: *Document, doc: *Document) !void {
    const al = testing.allocator;
    const count = try plain.pageCount();
    try testing.expectEqual(count, try doc.pageCount());
    try testing.expect(count > 0);
    var images_seen: usize = 0;
    var p: i32 = 0;
    while (p < count) : (p += 1) {
        var want_page = try plain.loadPage(p);
        defer want_page.deinit();
        var got_page = try doc.loadPage(p);
        defer got_page.deinit();

        _ = try doc.needsPassword();
        const want_text = try want_page.getText(al);
        defer al.free(want_text);
        const got_text = try got_page.getText(al);
        defer al.free(got_text);
        try testing.expect(std.mem.indexOf(u8, want_text, "Encrypted fixture page") != null);
        try testing.expectEqualStrings(want_text, got_text);

        _ = try doc.needsPassword();
        var want_pix = try want_page.render(.{});
        defer want_pix.deinit();
        var got_pix = try got_page.render(.{});
        defer got_pix.deinit();
        try testing.expectEqual(want_pix.width(), got_pix.width());
        try testing.expectEqual(want_pix.height(), got_pix.height());
        try testing.expectEqual(want_pix.stride(), got_pix.stride());
        const len: usize = @intCast(want_pix.stride() * want_pix.height());
        try testing.expectEqualSlices(u8, want_pix.samples()[0..len], got_pix.samples()[0..len]);

        _ = doc.isEncrypted();
        const want_list = try want_page.getImages(al);
        defer al.free(want_list);
        const got_list = try got_page.getImages(al);
        defer al.free(got_list);
        try testing.expectEqual(want_list.len, got_list.len);
        for (want_list, got_list) |w, g| {
            try testing.expectEqual(w.xref, g.xref);
            _ = try doc.needsPassword();
            var want_img = try plain.extractImage(al, w.xref);
            defer want_img.deinit(al);
            var got_img = try doc.extractImage(al, g.xref);
            defer got_img.deinit(al);
            try testing.expectEqualStrings(want_img.ext, got_img.ext);
            try testing.expectEqualSlices(u8, want_img.image, got_img.image);
            images_seen += 1;
        }
    }
    try testing.expect(images_seen > 0);
}

test "needsPassword/isEncrypted after authenticate keep the document decryptable (AES-256, RC4)" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var plain = try Document.open(&ctx, plain_pdf);
    defer plain.deinit();

    for (encrypted_fixtures) |fx| {
        errdefer std.debug.print("fixture: {s}\n", .{fx.path});
        var doc = try Document.open(&ctx, fx.path);
        defer doc.deinit();

        // PyMuPDF: needs_pass and is_encrypted are both true while locked.
        try expectState(&doc, true, true);
        try testing.expect(!try doc.authenticate(""));
        try testing.expect(!try doc.authenticate("wrong"));
        try expectState(&doc, true, true);

        try testing.expect(try doc.authenticate(user_pw));
        // needs_pass stays true, is_encrypted flips to false.
        try expectState(&doc, true, false);
        try expectSameContent(&plain, &doc);
        try expectState(&doc, true, false);

        // Metadata and permissions do not re-authenticate either.
        var meta = try doc.getAllMetadata(testing.allocator);
        defer meta.deinit();
        try testing.expectEqualStrings(fx.encryption, meta.encryption.?);
        _ = try doc.permissions();
        try expectSameContent(&plain, &doc);
    }
}

test "the password getters before authenticate do not break it" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var plain = try Document.open(&ctx, plain_pdf);
    defer plain.deinit();

    for (encrypted_fixtures) |fx| {
        // authenticate first, getters afterwards.
        var doc = try Document.open(&ctx, fx.path);
        defer doc.deinit();
        try testing.expect(try doc.authenticate(user_pw));
        try expectState(&doc, true, false);
        try expectSameContent(&plain, &doc);
    }
}

test "a failed authenticate after a successful one keeps the document unlocked" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var plain = try Document.open(&ctx, plain_pdf);
    defer plain.deinit();

    for (encrypted_fixtures) |fx| {
        var doc = try Document.open(&ctx, fx.path);
        defer doc.deinit();
        try testing.expect(try doc.authenticate(user_pw));
        // A wrong guess at the owner password: MuPDF clears the key while
        // trying it, the wrapper puts the user password's key back.
        try testing.expect(!try doc.authenticate("not-the-owner"));
        try testing.expect(!try doc.authenticate(""));
        try expectState(&doc, true, false);
        try expectSameContent(&plain, &doc);

        // Upgrading to the owner password still works, and sticks.
        try testing.expect(try doc.authenticate(owner_pw));
        try testing.expect(!try doc.authenticate("wrong"));
        try expectState(&doc, true, false);
        try expectSameContent(&plain, &doc);
    }
}

test "saving an authenticated document after the password getters" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var plain = try Document.open(&ctx, plain_pdf);
    defer plain.deinit();
    const al = testing.allocator;

    for (encrypted_fixtures) |fx| {
        var doc = try Document.open(&ctx, fx.path);
        defer doc.deinit();
        try testing.expect(try doc.authenticate(owner_pw));
        try expectState(&doc, true, false);

        // Copy that keeps the encryption.
        const kept = try doc.saveToMemory(al, .{});
        defer al.free(kept);
        var locked = try Document.openFromMemory(&ctx, kept, "application/pdf");
        defer locked.deinit();
        try expectState(&locked, true, true);
        try testing.expect(try locked.authenticate(user_pw));
        try expectState(&locked, true, false);
        try expectSameContent(&plain, &locked);

        // Decrypted copy. (Last: in MuPDF, as in PyMuPDF, a decrypting save
        // also drops the encryption from later `.keep` saves.)
        _ = try doc.needsPassword();
        const decrypted = try doc.saveToMemory(al, .{ .encryption = .none });
        defer al.free(decrypted);
        var open_doc = try Document.openFromMemory(&ctx, decrypted, "application/pdf");
        defer open_doc.deinit();
        try testing.expect(!try open_doc.needsPassword());
        try testing.expect(!open_doc.isEncrypted());
        try testing.expect(!open_doc.hasEncryption());
        try expectSameContent(&plain, &open_doc);
    }
}

test "owner-only encryption: no password needed, owner rights survive the getters" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var plain = try Document.open(&ctx, plain_pdf);
    defer plain.deinit();
    const al = testing.allocator;

    var perms = document.Permissions.all;
    perms.copy = false;
    const bytes = try plain.saveToMemory(al, .{
        .encryption = .aes_256,
        .owner_password = owner_pw,
        .permissions = perms,
    });
    defer al.free(bytes);

    var doc = try Document.openFromMemory(&ctx, bytes, "application/pdf");
    defer doc.deinit();
    // PyMuPDF: needs_pass == 0 and is_encrypted == False for an empty user password.
    try expectState(&doc, false, false);
    try testing.expect(!(try doc.permissions()).copy);

    try testing.expect(try doc.authenticate(owner_pw));
    // Asking MuPDF again would retry "" and drop back to user rights.
    try expectState(&doc, false, false);
    try testing.expect((try doc.permissions()).copy);
    try expectSameContent(&plain, &doc);

    // A failed attempt falls back to the key that worked, the owner's.
    try testing.expect(!try doc.authenticate("wrong"));
    try testing.expect((try doc.permissions()).copy);
    try expectSameContent(&plain, &doc);
}

test "unencrypted and non-PDF documents report no password state" {
    var ctx = try Context.init();
    defer ctx.deinit();
    var doc = try Document.open(&ctx, plain_pdf);
    defer doc.deinit();
    for (0..2) |_| {
        try testing.expect(!try doc.needsPassword());
        try testing.expect(!doc.isEncrypted());
        try testing.expect(!doc.hasEncryption());
        try testing.expect(try doc.authenticate("anything"));
    }

    var svg = try Document.open(&ctx, "tests/fixtures/formats/sample.svg");
    defer svg.deinit();
    try testing.expect(!try svg.needsPassword());
    try testing.expect(!svg.isEncrypted());
    try testing.expect(!svg.hasEncryption());
}
