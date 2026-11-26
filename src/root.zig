//! By convention, root.zig is the root source file when making a package.
pub const Book = @import("book.zig");
pub const trace = @import("trace.zig");

test {
    _ = @import("paginate.zig");
    _ = @import("xml.zig");
    _ = trace;
}
