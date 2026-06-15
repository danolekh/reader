const std = @import("std");
const Io = std.Io;

const reader = @import("reader");
const Epub = @import("epub.zig");
const Book = @import("book.zig");
const Xml = @import("xml.zig");

const ReaderEror = error{MissingPath};

fn getBookPath(alloc: std.mem.Allocator, args: std.process.Args) ![:0]u8 {
    const slice = try args.toSlice(alloc);
    defer alloc.free(slice);
    if (slice.len < 2) return ReaderEror.MissingPath;
    return try alloc.dupeSentinel(u8, slice[1], 0);
}

// don't forget to defer fileReader.file.close(io)
fn getFileReader(io: std.Io, path: [:0]u8, buf: []u8) !std.Io.File.Reader {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    return file.reader(io, buf);
}

fn readBookFile(alloc: std.mem.Allocator, fileReader: *std.Io.File.Reader) !void {
    Epub.isEpub(&fileReader.interface) catch |err| switch (err) {
        error.NotEpubError => {
            std.log.err("Provided file is not an epub", .{});
            return;
        },
        else => return err,
    };

    const contents = try fileReader.interface.allocRemaining(alloc, .unlimited);
    defer alloc.free(contents);

    std.log.info("read {d} bytes", .{contents.len});
    std.log.info("read {d} kilobytes", .{contents.len / 1000});
    var hex: [48]u8 = undefined;
    var w: std.Io.Writer = .fixed(&hex);
    for (contents[0..@min(16, contents.len)]) |b| try w.print("{x:0>2} ", .{b});
    std.log.info("first 16 bytes: {s}", .{w.buffered()});

    var it = try std.zip.Iterator.init(fileReader);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;

    const cdHeaderSize = @sizeOf(std.zip.CentralDirectoryFileHeader);

    while (try it.next()) |entry| {
        try fileReader.seekTo(entry.header_zip_offset + cdHeaderSize);
        const name = name_buf[0..entry.filename_len];
        try fileReader.interface.readSliceAll(name);

        std.log.info("filename: {s}", .{name});
    }
}

const eocdMagic = [_]u8{ 0x50, 0x4B, 0x05, 0x06 };

fn findEOCD(alloc: std.mem.Allocator, fileReader: *std.Io.File.Reader) !void {
    const contents = try fileReader.interface.allocRemaining(alloc, .unlimited);
    defer alloc.free(contents);

    const index = std.mem.lastIndexOf(u8, contents, &eocdMagic);

    std.log.info("EOCD is located at {any} byte", .{index});
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;

    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const bookPath = getBookPath(alloc, init.minimal.args) catch |err| switch (err) {
        error.MissingPath => {
            std.log.err("Book path is not provided", .{});
            return;
        },
        else => return err,
    };
    defer alloc.free(bookPath);

    var book = try Book.init(alloc, init.io, bookPath);
    defer book.deinit();

    const chapters = book.chapters();
    for (chapters.items) |chapter| {
        std.log.debug("chapter {s}", .{chapter});
        try book.readChapter(chapter);
    }

    // for (book.opfData.spine.items, 0..) |item, idx| {
    //     const mi = book.opfData.manifest.get(item);
    //     if (mi) |mitem| {
    //         std.log.debug("spine item {s} href {s} media type {s}", .{ item, mitem.href, mitem.mediaType });

    //         if (idx == 1) {
    //             const content = try book.epub.getEntryContent(alloc, mitem.href);
    //             var chunks = try Xml.parse(alloc, content);
    //             defer Xml.deinitChunks(alloc, &chunks);
    //             for (chunks.items) |chunk| {
    //                 switch (chunk) {
    //                     .text => |t| {
    //                         std.log.debug("{s}", .{t});
    //                     },
    //                     else => {},
    //                 }
    //             }
    //             defer alloc.free(content);
    //         }
    //     }
    // }
}

test "simple test" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(i32) = .empty;
    defer list.deinit(gpa); // Try commenting this out and see if zig detects the memory leak!
    try list.append(gpa, 42);
    try std.testing.expectEqual(@as(i32, 42), list.pop());
}

test "fuzz example" {
    try std.testing.fuzz({}, testOne, .{});
}

fn testOne(context: void, smith: *std.testing.Smith) !void {
    _ = context;
    // Try passing `--fuzz` to `zig build test` and see if it manages to fail this test case!

    const gpa = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    while (!smith.eos()) switch (smith.value(enum { add_data, dup_data })) {
        .add_data => {
            const slice = try list.addManyAsSlice(gpa, smith.value(u4));
            smith.bytes(slice);
        },
        .dup_data => {
            if (list.items.len == 0) continue;
            if (list.items.len > std.math.maxInt(u32)) return error.SkipZigTest;
            const len = smith.valueRangeAtMost(u32, 1, @min(32, list.items.len));
            const off = smith.valueRangeAtMost(u32, 0, @intCast(list.items.len - len));
            try list.appendSlice(gpa, list.items[off..][0..len]);
            try std.testing.expectEqualSlices(
                u8,
                list.items[off..][0..len],
                list.items[list.items.len - len ..],
            );
        },
    };
}
