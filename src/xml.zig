const std = @import("std");
const testing = std.testing;

const Utf8Iterator = std.unicode.Utf8Iterator;

pub const ParseError = error{
    EndOfStream,
    UnexpectedToken,
    InvalidQuote,
    InvalidUtf8,
};

pub const ReadResult = struct {
    slice: []const u8,
    terminator: u21,
};

pub const Attribute = struct {
    name: []const u8,
    value: []const u8,
};

// pub const Diagnostics = struct {
//     offset: usize = 0,
//     found: u21 = 0,
//     expected: []const u8 = "",
// };

pub const TagData = struct {
    name: []const u8,
    attributes: ?std.ArrayList(Attribute),

    pub fn getAttr(self: TagData, name: []const u8) ?[]const u8 {
        for (self.attributes.?.items) |a| {
            if (std.mem.eql(u8, a.name, name)) return a.value;
        }

        return null;
    }
};

pub const Chunk = union(enum) {
    open_tag: TagData,
    close_tag: []const u8,
    self_closing_tag: TagData,
    processing_instruction: TagData,
    text: []const u8,

    pub fn deinit(self: *Chunk, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .open_tag => |*data| if (data.attributes) |*attrs| attrs.deinit(allocator),
            .self_closing_tag => |*data| if (data.attributes) |*attrs| attrs.deinit(allocator),
            .processing_instruction => |*data| if (data.attributes) |*attrs| attrs.deinit(allocator),
            .close_tag, .text => {},
        }
    }
};

pub const TagType = enum { Opening, Closing, SelfClosing, ProcessingInstruction };

pub const Tag = struct {
    name: []const u8,
    type: TagType,
    attributes: ?std.ArrayList(Attribute),
};

pub fn isWhitespace(codepoint: u21) bool {
    return switch (codepoint) {
        ' ', '\n', '\t', '\r' => true,
        else => false,
    };
}

pub fn skipWhitespace(iter: *Utf8Iterator) ParseError!u21 {
    while (iter.nextCodepoint()) |cp| {
        if (!isWhitespace(cp)) {
            return cp;
        }
    }
    return ParseError.EndOfStream;
}

pub fn expect(iter: *Utf8Iterator, expected: u21) ParseError!void {
    const cp = iter.nextCodepoint() orelse return ParseError.EndOfStream;
    if (cp != expected) {
        return ParseError.UnexpectedToken;
    }
}

fn isNameTerminator(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', '/', '>', '=' => true,
        else => false,
    };
}

fn isQuote(cp: u21) bool {
    return switch (cp) {
        '"', '\'' => true,
        else => false,
    };
}

// assumes we are after first name char
pub fn readName(iter: *Utf8Iterator, content: []const u8) ParseError!ReadResult {
    const start = iter.i - 1;

    while (iter.nextCodepoint()) |cp| {
        if (isNameTerminator(cp)) {
            return .{
                .slice = content[start .. iter.i - 1],
                .terminator = cp,
            };
        }
    }
    // eo
    if (iter.i > start) {
        return .{
            .slice = content[start..],
            .terminator = 0,
        };
    }
    return ParseError.EndOfStream;
}

/// assumes we are after first quote
pub fn readQuotedString(iter: *Utf8Iterator, content: []const u8, original_quote: u21) ParseError![]const u8 {
    const start = iter.i;

    while (iter.nextCodepoint()) |cp| {
        if (cp == original_quote) {
            return content[start .. iter.i - 1];
        }
    }
    return ParseError.EndOfStream;
}

pub fn peekCodepoint(iter: *Utf8Iterator) ?u21 {
    const prev = iter.i;
    const next = iter.nextCodepoint();
    iter.i = prev;
    return next;
}

/// assumes iterator is positioned right after `<`.
pub fn skipComment(iter: *Utf8Iterator, content: []const u8) ParseError!bool {
    const saved = iter.i;

    // Check if content starts with "!--"
    if (content.len < iter.i + 3 or
        content[iter.i] != '!' or
        content[iter.i + 1] != '-' or
        content[iter.i + 2] != '-')
    {
        return false;
    }

    // Advance past "!--"
    iter.i += 3;

    // Scan for "-->"
    var dash_count: u8 = 0;
    while (iter.nextCodepoint()) |cp| {
        if (cp == '-') {
            dash_count += 1;
        } else if (cp == '>' and dash_count >= 2) {
            return true;
        } else {
            if (dash_count >= 2) {
                // "--" found inside comment body before "-->", which is invalid XML
                return ParseError.UnexpectedToken;
            }
            dash_count = 0;
        }
    }

    // Reached end of input without finding "-->"
    iter.i = saved;
    return ParseError.EndOfStream;
}

/// Assumes iter is after first character of attribute name
pub fn readAttribute(iter: *Utf8Iterator, content: []const u8) ParseError!Attribute {
    const name_result = try readName(iter, content);

    var cp = name_result.terminator;
    if (isWhitespace(cp)) {
        cp = try skipWhitespace(iter);
    }

    if (cp != '=') {
        return ParseError.UnexpectedToken;
    }

    var quote_cp = iter.nextCodepoint() orelse return ParseError.EndOfStream;
    if (isWhitespace(quote_cp)) {
        quote_cp = try skipWhitespace(iter);
    }

    if (!isQuote(quote_cp)) {
        return ParseError.UnexpectedToken;
    }

    const value = try readQuotedString(iter, content, quote_cp);

    return .{
        .name = name_result.slice,
        .value = value,
    };
}

// assumes iter is after the first '<'
pub fn parseTag(allocator: std.mem.Allocator, iter: *Utf8Iterator, content: []const u8) (ParseError || std.mem.Allocator.Error)!Tag {
    var next: u21 = iter.nextCodepoint() orelse return ParseError.EndOfStream;
    if (next == '?') {
        // processing instruction tag
        _ = iter.nextCodepoint() orelse return ParseError.EndOfStream;
        const tag_result = try readName(iter, content);
        var terminator = tag_result.terminator;
        if (isWhitespace(tag_result.terminator)) terminator = try skipWhitespace(iter);
        var attributes = try std.ArrayList(Attribute).initCapacity(allocator, 1);
        errdefer attributes.deinit(allocator);
        while (terminator != '?') {
            const attr = try readAttribute(iter, content);
            try attributes.append(allocator, attr);
            terminator = iter.nextCodepoint() orelse return ParseError.EndOfStream;
            if (isWhitespace(terminator)) terminator = try skipWhitespace(iter);
        }
        try expect(iter, '>');
        return Tag{ .name = tag_result.slice, .attributes = attributes, .type = .ProcessingInstruction };
    }
    if (next == '/') {
        // ending type tag
        _ = iter.nextCodepoint() orelse return ParseError.EndOfStream;
        const tag_result = try readName(iter, content);
        var terminator = tag_result.terminator;
        if (isWhitespace(tag_result.terminator)) terminator = try skipWhitespace(iter);
        if (terminator != '>') return ParseError.UnexpectedToken;
        return Tag{
            .attributes = null,
            .name = tag_result.slice,
            .type = .Closing,
        };
    }
    if (isWhitespace(next)) next = try skipWhitespace(iter);
    // read tag name
    const tag_name_res = try readName(iter, content);
    var terminator = tag_name_res.terminator;
    if (isWhitespace(terminator)) terminator = try skipWhitespace(iter);
    var attributes = try std.ArrayList(Attribute).initCapacity(allocator, 1);
    errdefer attributes.deinit(allocator);
    while (terminator != '/' and terminator != '>') {
        const attr = try readAttribute(iter, content);
        try attributes.append(allocator, attr);
        terminator = iter.nextCodepoint() orelse return ParseError.EndOfStream;
        if (isWhitespace(terminator)) terminator = try skipWhitespace(iter);
    }
    if (terminator == '/') {
        try expect(iter, '>');
        return Tag{
            .attributes = attributes,
            .name = tag_name_res.slice,
            .type = .SelfClosing,
        };
    }

    return Tag{
        .attributes = attributes,
        .name = tag_name_res.slice,
        .type = .Opening,
    };
}
fn TagToEvent(tag: Tag) Chunk {
    return switch (tag.type) {
        .Opening => .{ .open_tag = .{ .name = tag.name, .attributes = tag.attributes } },
        .Closing => .{ .close_tag = tag.name },
        .SelfClosing => .{ .self_closing_tag = .{ .name = tag.name, .attributes = tag.attributes } },
        .ProcessingInstruction => .{ .processing_instruction = .{ .name = tag.name, .attributes = tag.attributes } },
    };
}

pub fn deinitChunks(allocator: std.mem.Allocator, chunks: *std.ArrayList(Chunk)) void {
    for (chunks.items) |*chunk| {
        chunk.deinit(allocator);
    }
    chunks.deinit(allocator);
}

pub fn parse(allocator: std.mem.Allocator, content: []const u8) (ParseError || std.mem.Allocator.Error)!std.ArrayList(Chunk) {
    var events: std.ArrayList(Chunk) = .empty;
    errdefer deinitChunks(allocator, &events);
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };

    while (iter.i < content.len) {
        if (content[iter.i] != '<') {
            const start = iter.i;
            while (iter.i < content.len and content[iter.i] != '<') {
                _ = iter.nextCodepoint();
            }
            try events.append(allocator, .{ .text = content[start..iter.i] });
        } else {
            _ = iter.nextCodepoint(); // consume '<'
            if (try skipComment(&iter, content)) continue;
            if (peekCodepoint(&iter) == '!') {
                // declaration like <!DOCTYPE html>
                while (iter.nextCodepoint()) |cp| if (cp == '>') break;
                continue;
            }
            const tag = try parseTag(allocator, &iter, content);
            try events.append(allocator, TagToEvent(tag));
        }
    }

    return events;
}

test "skipWhitespace: skips spaces and returns first non-whitespace" {
    const content = "   hello";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const cp = try skipWhitespace(&iter);
    try testing.expectEqual(@as(u21, 'h'), cp);
}

test "skipWhitespace: skips tabs and newlines" {
    const content = "\t\n\r world";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const cp = try skipWhitespace(&iter);
    try testing.expectEqual(@as(u21, 'w'), cp);
}

test "skipWhitespace: returns EndOfStream on all whitespace" {
    const content = "   \t\n";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const result = skipWhitespace(&iter);
    try testing.expectError(ParseError.EndOfStream, result);
}

test "skipWhitespace: returns first char if no leading whitespace" {
    const content = "hello";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const cp = try skipWhitespace(&iter);
    try testing.expectEqual(@as(u21, 'h'), cp);
}

test "skipWhitespace: returns EndOfStream on empty input" {
    const content = "";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const result = skipWhitespace(&iter);
    try testing.expectError(ParseError.EndOfStream, result);
}

test "readName: reads until space terminator" {
    const content = "tagname rest";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint(); // consume first char
    const result = try readName(&iter, content);
    try testing.expectEqualStrings("tagname", result.slice);
    try testing.expectEqual(@as(u21, ' '), result.terminator);
}

test "readName: reads until > terminator" {
    const content = "div>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = try readName(&iter, content);
    try testing.expectEqualStrings("div", result.slice);
    try testing.expectEqual(@as(u21, '>'), result.terminator);
}

test "readName: reads until / terminator" {
    const content = "br/>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = try readName(&iter, content);
    try testing.expectEqualStrings("br", result.slice);
    try testing.expectEqual(@as(u21, '/'), result.terminator);
}

test "readName: reads until = terminator" {
    const content = "attr=value";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = try readName(&iter, content);
    try testing.expectEqualStrings("attr", result.slice);
    try testing.expectEqual(@as(u21, '='), result.terminator);
}

test "readName: reads to end of input" {
    const content = "name";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = try readName(&iter, content);
    try testing.expectEqualStrings("name", result.slice);
    try testing.expectEqual(@as(u21, 0), result.terminator);
}

test "readName: single char followed by terminator" {
    const content = "a>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = try readName(&iter, content);
    try testing.expectEqualStrings("a", result.slice);
    try testing.expectEqual(@as(u21, '>'), result.terminator);
}

test "readName: reads until tab terminator" {
    const content = "foo\tbar";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = try readName(&iter, content);
    try testing.expectEqualStrings("foo", result.slice);
    try testing.expectEqual(@as(u21, '\t'), result.terminator);
}

test "readQuotedString: reads double-quoted string" {
    const content = "\"hello\"";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint(); // consume opening quote
    const result = try readQuotedString(&iter, content, '"');
    try testing.expectEqualStrings("hello", result);
}

test "readQuotedString: reads single-quoted string" {
    const content = "'world'";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = try readQuotedString(&iter, content, '\'');
    try testing.expectEqualStrings("world", result);
}

test "readQuotedString: returns EndOfStream on unterminated" {
    const content = "\"hello";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = readQuotedString(&iter, content, '"');
    try testing.expectError(ParseError.EndOfStream, result);
}

test "readQuotedString: reads empty quoted string" {
    const content = "\"\"";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = try readQuotedString(&iter, content, '"');
    try testing.expectEqualStrings("", result);
}

test "readQuotedString: reads string with spaces" {
    const content = "\"hello world\"";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = try readQuotedString(&iter, content, '"');
    try testing.expectEqualStrings("hello world", result);
}

test "readAttribute: reads simple name=value" {
    const content = "class=\"main\"";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const attr = try readAttribute(&iter, content);
    try testing.expectEqualStrings("class", attr.name);
    try testing.expectEqualStrings("main", attr.value);
}

test "readAttribute: reads with single quotes" {
    const content = "href='link'";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const attr = try readAttribute(&iter, content);
    try testing.expectEqualStrings("href", attr.name);
    try testing.expectEqualStrings("link", attr.value);
}

test "readAttribute: reads with spaces around =" {
    const content = "id = \"foo\"";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const attr = try readAttribute(&iter, content);
    try testing.expectEqualStrings("id", attr.name);
    try testing.expectEqualStrings("foo", attr.value);
}

test "readAttribute: returns error when no =" {
    const content = "name>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    _ = iter.nextCodepoint();
    const result = readAttribute(&iter, content);
    try testing.expectError(ParseError.UnexpectedToken, result);
}

test "parseTag: simple opening tag" {
    const content = "div>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    var tag = try parseTag(testing.allocator, &iter, content);
    defer if (tag.attributes) |*attrs| attrs.deinit(testing.allocator);
    try testing.expectEqualStrings("div", tag.name);
    try testing.expectEqual(TagType.Opening, tag.type);
}

test "parseTag: closing tag" {
    const content = "/div>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    var tag = try parseTag(testing.allocator, &iter, content);
    defer if (tag.attributes) |*attrs| attrs.deinit(testing.allocator);
    try testing.expectEqualStrings("div", tag.name);
    try testing.expectEqual(TagType.Closing, tag.type);
}

test "parseTag: self-closing tag" {
    const content = "br/>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    var tag = try parseTag(testing.allocator, &iter, content);
    defer if (tag.attributes) |*attrs| attrs.deinit(testing.allocator);
    try testing.expectEqualStrings("br", tag.name);
    try testing.expectEqual(TagType.SelfClosing, tag.type);
}

test "parseTag: opening tag with one attribute" {
    const content = "div class=\"main\">";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    var tag = try parseTag(testing.allocator, &iter, content);
    defer if (tag.attributes) |*attrs| attrs.deinit(testing.allocator);
    try testing.expectEqualStrings("div", tag.name);
    try testing.expectEqual(TagType.Opening, tag.type);
    try testing.expectEqual(@as(usize, 1), tag.attributes.?.items.len);
    try testing.expectEqualStrings("class", tag.attributes.?.items[0].name);
    try testing.expectEqualStrings("main", tag.attributes.?.items[0].value);
}

test "parseTag: self-closing tag with attributes" {
    const content = "img src=\"a.png\" alt=\"hi\"/>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    var tag = try parseTag(testing.allocator, &iter, content);
    defer if (tag.attributes) |*attrs| attrs.deinit(testing.allocator);
    try testing.expectEqualStrings("img", tag.name);
    try testing.expectEqual(TagType.SelfClosing, tag.type);
    try testing.expectEqual(@as(usize, 2), tag.attributes.?.items.len);
}

test "parseTag: closing tag returns Closing not SelfClosing" {
    // Verifies the tag type is Closing for </foo>, not SelfClosing
    const content = "/foo>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    var tag = try parseTag(testing.allocator, &iter, content);
    defer if (tag.attributes) |*attrs| attrs.deinit(testing.allocator);
    try testing.expectEqual(TagType.Closing, tag.type);
}

test "parseTag: error on unexpected end" {
    const content = "";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const result = parseTag(testing.allocator, &iter, content);
    try testing.expectError(ParseError.EndOfStream, result);
}

test "parse: empty input" {
    var events = try parse(testing.allocator, "");
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 0), events.items.len);
}

test "parse: single self-closing tag" {
    var events = try parse(testing.allocator, "<br/>");
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    try testing.expectEqualStrings("br", events.items[0].self_closing_tag.name);
}

test "parse: open and close with text" {
    var events = try parse(testing.allocator, "<div>hello</div>");
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    try testing.expectEqualStrings("div", events.items[0].open_tag.name);
    try testing.expectEqualStrings("hello", events.items[1].text);
    try testing.expectEqualStrings("div", events.items[2].close_tag);
}

test "parse: processing instruction" {
    var events = try parse(testing.allocator, "<?xml version='1.0'?>");
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    try testing.expectEqualStrings("xml", events.items[0].processing_instruction.name);
    const attrs = events.items[0].processing_instruction.attributes.?.items;
    try testing.expectEqual(@as(usize, 1), attrs.len);
    try testing.expectEqualStrings("version", attrs[0].name);
    try testing.expectEqualStrings("1.0", attrs[0].value);
}

test "parse: nested tags" {
    var events = try parse(testing.allocator, "<div><span>text</span></div>");
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 5), events.items.len);
    try testing.expectEqualStrings("div", events.items[0].open_tag.name);
    try testing.expectEqualStrings("span", events.items[1].open_tag.name);
    try testing.expectEqualStrings("text", events.items[2].text);
    try testing.expectEqualStrings("span", events.items[3].close_tag);
    try testing.expectEqualStrings("div", events.items[4].close_tag);
}

test "parse: tag with attributes preserved" {
    var events = try parse(testing.allocator, "<div class=\"main\">content</div>");
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    const attrs = events.items[0].open_tag.attributes.?.items;
    try testing.expectEqual(@as(usize, 1), attrs.len);
    try testing.expectEqualStrings("class", attrs[0].name);
    try testing.expectEqualStrings("main", attrs[0].value);
    try testing.expectEqualStrings("content", events.items[1].text);
}

test "parse: full document" {
    const xml = "<?xml version='1.0'?><root><item id=\"1\"/>text</root>";
    var events = try parse(testing.allocator, xml);
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 5), events.items.len);
    try testing.expectEqualStrings("xml", events.items[0].processing_instruction.name);
    try testing.expectEqualStrings("root", events.items[1].open_tag.name);
    try testing.expectEqualStrings("item", events.items[2].self_closing_tag.name);
    try testing.expectEqualStrings("text", events.items[3].text);
    try testing.expectEqualStrings("root", events.items[4].close_tag);
}

test "parse: text only no tags" {
    var events = try parse(testing.allocator, "just text");
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    try testing.expectEqualStrings("just text", events.items[0].text);
}

test "skipComment: valid comment" {
    const content = "!-- a comment -->";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const result = try skipComment(&iter, content);
    try testing.expect(result);
    try testing.expectEqual(content.len, iter.i);
}

test "skipComment: not a comment (regular tag)" {
    const content = "div>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const result = try skipComment(&iter, content);
    try testing.expect(!result);
    try testing.expectEqual(@as(usize, 0), iter.i);
}

test "skipComment: empty comment" {
    const content = "!---->";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const result = try skipComment(&iter, content);
    try testing.expect(result);
    try testing.expectEqual(content.len, iter.i);
}

test "skipComment: comment with embedded content" {
    const content = "!-- <tag> stuff -->";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const result = try skipComment(&iter, content);
    try testing.expect(result);
    try testing.expectEqual(content.len, iter.i);
}

test "skipComment: unterminated comment" {
    const content = "!-- no end";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const result = skipComment(&iter, content);
    try testing.expectError(ParseError.EndOfStream, result);
}

test "skipComment: double dash inside comment" {
    const content = "!-- bad -- text -->";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const result = skipComment(&iter, content);
    try testing.expectError(ParseError.UnexpectedToken, result);
}

test "skipComment: not a comment (just !)" {
    const content = "!doctype>";
    var iter = Utf8Iterator{ .bytes = content, .i = 0 };
    const result = try skipComment(&iter, content);
    try testing.expect(!result);
    try testing.expectEqual(@as(usize, 0), iter.i);
}

test "parse: comments in various positions" {
    const xml = "<!-- header comment --><root><!-- inner --><item id=\"1\"/>text<!-- between --><item id=\"2\"/></root><!-- trailing -->";
    var events = try parse(testing.allocator, xml);
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 5), events.items.len);
    try testing.expectEqualStrings("root", events.items[0].open_tag.name);
    try testing.expectEqualStrings("item", events.items[1].self_closing_tag.name);
    try testing.expectEqualStrings("text", events.items[2].text);
    try testing.expectEqualStrings("item", events.items[3].self_closing_tag.name);
    try testing.expectEqualStrings("root", events.items[4].close_tag);
}

test "parse: skips DOCTYPE declaration" {
    var events = try parse(testing.allocator, "<!DOCTYPE html><root/>");
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    try testing.expectEqualStrings("root", events.items[0].self_closing_tag.name);
}

test "parse: skips XHTML 1.1 PUBLIC DOCTYPE with quotes and URL" {
    // the doctype real EPUB chapters actually use — quotes and a URL containing '/'
    const xml =
        "<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" " ++
        "\"http://www.w3.org/TR/xhtml11/DTD/xhtml11.dtd\">" ++
        "<html><body>hi</body></html>";
    var events = try parse(testing.allocator, xml);
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 5), events.items.len);
    try testing.expectEqualStrings("html", events.items[0].open_tag.name);
    try testing.expectEqualStrings("body", events.items[1].open_tag.name);
    try testing.expectEqualStrings("hi", events.items[2].text);
    try testing.expectEqualStrings("body", events.items[3].close_tag);
    try testing.expectEqualStrings("html", events.items[4].close_tag);
}

test "parse: DOCTYPE after xml declaration" {
    // the realistic preamble: <?xml ...?> then <!DOCTYPE ...> then the root
    var events = try parse(testing.allocator, "<?xml version='1.0'?><!DOCTYPE html><html/>");
    defer deinitChunks(testing.allocator, &events);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    try testing.expectEqualStrings("xml", events.items[0].processing_instruction.name);
    try testing.expectEqualStrings("html", events.items[1].self_closing_tag.name);
}
