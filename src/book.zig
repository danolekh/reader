const std = @import("std");
const Xml = @import("xml.zig");
const Epub = @import("epub.zig");

const eql = std.mem.eql;

const ManifestItem = struct { href: []const u8, mediaType: []const u8 };
const OpfData = struct {
    title: ?[]const u8,
    author: ?[]const u8,
    manifest: std.StringHashMap(ManifestItem), // id to tag
    spine: std.ArrayList([]const u8),
};

const BookError = error{ChapterNotFound};

epub: Epub,
opfData: OpfData,

const Self = @This();

const containerXmlPath = "META-INF/container.xml";

pub fn init(
    alloc: std.mem.Allocator,
    io: std.Io,
    path: [:0]const u8,
) !Self {
    var epub = try Epub.init(alloc, io, path);
    errdefer epub.deinit();
    try epub.verifyEpub();

    const a = epub.arena.allocator();

    const rootfilePath = try getRootfilePath(alloc, &epub);
    const opfBaseDir = std.fs.path.dirnamePosix(rootfilePath) orelse "";
    defer alloc.free(rootfilePath);

    const opfContent = try epub.getEntryContent(alloc, rootfilePath);
    defer alloc.free(opfContent);

    var opfXml = try Xml.parse(alloc, opfContent);
    defer Xml.deinitChunks(alloc, &opfXml);

    const opfData = try getOpfData(a, opfXml, opfBaseDir);

    std.log.debug("title {?s} author {?s}", .{ opfData.title, opfData.author });

    for (opfData.spine.items) |item| {
        std.log.debug("spine item {s}", .{item});
    }

    return .{
        .opfData = opfData,
        .epub = epub,
    };
}

pub fn chapters(self: *Self) std.ArrayList([]const u8) {
    return self.opfData.spine;
}

pub fn chapterManifestItem(self: *Self, chapter: []const u8) !ManifestItem {
    return self.opfData.manifest.get(chapter) orelse BookError.ChapterNotFound;
}

pub fn readChapter(self: *Self, chapter: []const u8) !void {
    // const io = self.epub.io;
    const alloc = self.epub.allocator;
    const chapterManifest = try self.chapterManifestItem(chapter);
    const href = chapterManifest.href;
    std.log.debug("manifest href {s}", .{href});

    const content = try self.epub.getEntryContent(alloc, href);
    defer alloc.free(content);

    var chunks = try Xml.parse(alloc, content);
    defer Xml.deinitChunks(alloc, &chunks);

    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(alloc);

    for (chunks.items) |chunk| {
        switch (chunk) {
            .open_tag => |tag| {
                try stack.append(alloc, tag.name);
                const path = try std.mem.join(alloc, " > ", stack.items);
                defer alloc.free(path);
                std.log.info("{s}", .{path});
            },
            .close_tag => {
                _ = stack.pop();
            },
            .self_closing_tag => |tag| {
                try stack.append(alloc, tag.name);
                const path = try std.mem.join(alloc, " > ", stack.items);
                defer alloc.free(path);
                std.log.info("{s}", .{path});
                _ = stack.pop();
            },
            .text => |txt| {
                const trimmed = std.mem.trim(u8, txt, " \t\n\r");
                if (trimmed.len == 0) continue;
                std.log.info("{s}", .{trimmed});
            },
            else => {},
        }
    }
}

pub fn deinit(self: *Self) void {
    self.epub.deinit();
}

fn textAfter(xml: []const Xml.Chunk, idx: usize) ?[]const u8 {
    if (idx + 1 >= xml.len) return null;
    return switch (xml[idx + 1]) {
        .text => |txt| txt,
        else => null,
    };
}

fn getOpfData(alloc: std.mem.Allocator, xml: std.ArrayList(Xml.Chunk), opfBaseDir: []const u8) !OpfData {
    var title: ?[]const u8 = null;
    var author: ?[]const u8 = null;

    var manifest: std.StringHashMap(ManifestItem) = .init(alloc);
    var spine: std.ArrayList([]const u8) = .empty;

    for (xml.items, 0..) |chunk, idx| {
        switch (chunk) {
            .open_tag, .self_closing_tag => |t| {
                if (eql(u8, t.name, "dc:title")) {
                    if (textAfter(xml.items, idx)) |s| title = try alloc.dupe(u8, s);
                } else if (eql(u8, t.name, "dc:creator")) {
                    if (textAfter(xml.items, idx)) |s| author = try alloc.dupe(u8, s);
                } else if (eql(u8, t.name, "item")) {
                    const id = t.getAttr("id") orelse continue;
                    const href = t.getAttr("href") orelse continue;
                    const resolved = try resolveHref(alloc, opfBaseDir, href);

                    try manifest.put(try alloc.dupe(u8, id), .{ .href = resolved, .mediaType = try alloc.dupe(u8, t.getAttr("media-type") orelse "") });
                } else if (eql(u8, t.name, "itemref")) {
                    const idref = t.getAttr("idref") orelse continue;
                    try spine.append(alloc, try alloc.dupe(u8, idref));
                }
            },
            else => {},
        }
    }

    return .{ .title = title, .author = author, .manifest = manifest, .spine = spine };
}

fn resolveHref(alloc: std.mem.Allocator, base: []const u8, href: []const u8) ![]const u8 {
    const abs = try std.fs.path.resolvePosix(alloc, &.{ "/", base, href });
    return abs[1..];
}

fn getRootfilePath(alloc: std.mem.Allocator, epub: *Epub) ![]const u8 {
    const xml = try epub.getEntryContent(alloc, containerXmlPath);
    defer alloc.free(xml);

    var parsed = try Xml.parse(alloc, xml);
    defer Xml.deinitChunks(alloc, &parsed);

    for (parsed.items) |item| {
        switch (item) {
            .open_tag, .self_closing_tag => |t| {
                if (std.mem.eql(u8, "rootfile", t.name)) {
                    for (t.attributes.?.items) |attr| {
                        if (std.mem.eql(u8, attr.name, "full-path")) {
                            const owned = try alloc.dupe(u8, attr.value);
                            return owned;
                        }
                    }

                    break;
                }
            },
            else => {},
        }
    }
    return error.RootFilePathNotFound;
}
