const std = @import("std");
const Io = std.Io;

const reader = @import("reader");

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;

    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    // Accessing command line arguments:
    const args = try init.minimal.args.toSlice(alloc);
    defer alloc.free(args);

    const bookPath = args[1];

    // In order to do I/O operations need an `Io` instance.
    const io = init.io;

    const file = try Io.Dir.cwd().openFile(io, bookPath, .{});
    defer file.close(io);

    var buf: [4096]u8 = undefined;
    var file_reader = file.reader(io, &buf);
    const contents = try file_reader.interface.allocRemaining(alloc, .unlimited);
    defer alloc.free(contents);

    std.debug.print("read {d} bytes", .{contents.len});
    std.debug.print("read {d} kilobytes", .{contents.len / 1000});
    for (contents[0..@min(16, contents.len)]) |b| std.debug.print("{x:0>2} ", .{b});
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
