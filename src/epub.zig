const std = @import("std");
const Xml = @import("xml.zig");

const cd_header_size = @sizeOf(std.zip.CentralDirectoryFileHeader);

index: std.StringHashMapUnmanaged(std.zip.Iterator.Entry),
allocator: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
io: std.Io,
file: std.Io.File,

const Self = @This();

const EpubError = error{EntryNotFound};

pub fn init(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: [:0]const u8,
) !Self {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    errdefer file.close(io);

    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);

    var index: std.StringHashMapUnmanaged(std.zip.Iterator.Entry) = .empty;
    errdefer index.deinit(allocator);

    var it = try std.zip.Iterator.init(&reader);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;

    while (try it.next()) |entry| {
        try reader.seekTo(entry.header_zip_offset + cd_header_size);
        const name = name_buf[0..entry.filename_len];
        try reader.interface.readSliceAll(name);

        const owned = try a.dupe(u8, name);
        try index.put(allocator, owned, entry);
    }

    return .{ .allocator = allocator, .arena = arena, .io = io, .file = file, .index = index };
}

pub fn getEntry(self: *Self, key: []const u8) !std.zip.Iterator.Entry {
    return self.index.get(key) orelse return EpubError.EntryNotFound;
}

pub fn getEntryContent(self: *Self, alloc: std.mem.Allocator, key: []const u8) ![]const u8 {
    const entry = try self.getEntry(key);
    var buf: [4096]u8 = undefined;
    var file_reader = self.file.reader(self.io, &buf);
    try file_reader.seekTo(entry.file_offset);
    const local_header = try file_reader.interface.takeStruct(std.zip.LocalFileHeader, .little);
    const data_start = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + local_header.filename_len + local_header.extra_len;
    try file_reader.seekTo(data_start);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    switch (entry.compression_method) {
        .store => {
            try file_reader.interface.streamExact64(&out.writer, entry.uncompressed_size);
        },
        .deflate => {
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var dec: std.compress.flate.Decompress = .init(&file_reader.interface, .raw, &window);
            try dec.reader.streamExact64(&out.writer, entry.uncompressed_size);
        },
        else => return error.UnsupportedCompressionMethod,
    }

    return out.toOwnedSlice();
}

pub fn deinit(self: *Self) void {
    self.index.deinit(self.allocator);
    self.arena.deinit();
    self.file.close(self.io);
}
