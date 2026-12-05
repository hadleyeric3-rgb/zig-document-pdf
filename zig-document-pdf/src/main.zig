const std = @import("std");

const Allocator = std.mem.Allocator;

const Error = error{
    InvalidArguments,
    UnsupportedInput,
    InvalidJpeg,
    InvalidPng,
    UnsupportedPdfMerge,
    OutputExists,
    InvalidImage,
};

const ImageKind = enum { jpeg, png };

const ImageInfo = struct {
    kind: ImageKind,
    width: u32,
    height: u32,
    bits: u8 = 8,
    color_space: []const u8 = "DeviceRGB",
    components: u8 = 3,
    payload: []const u8,
};

fn writeAll(io: std.Io, file: std.Io.File, bytes: []const u8) !void {
    try file.writeStreamingAll(io, bytes);
}

fn readFile(io: std.Io, allocator: Allocator, path: []const u8) ![]u8 {
    return try std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(512 * 1024 * 1024),
    );
}

fn be32(p: []const u8) u32 {
    return (@as(u32, p[0]) << 24) | (@as(u32, p[1]) << 16) |
        (@as(u32, p[2]) << 8) | @as(u32, p[3]);
}

fn parseJpeg(data: []const u8) !ImageInfo {
    if (data.len < 4 or data[0] != 0xff or data[1] != 0xd8) return Error.InvalidJpeg;

    var i: usize = 2;
    while (i + 4 <= data.len) {
        if (data[i] != 0xff) {
            i += 1;
            continue;
        }
        while (i < data.len and data[i] == 0xff) : (i += 1) {}
        if (i >= data.len) break;
        const marker = data[i];
        i += 1;
        if (marker == 0xd9 or marker == 0xda) break;
        if (marker >= 0xd0 and marker <= 0xd7) continue;
        if (i + 2 > data.len) return Error.InvalidJpeg;
        const len = (@as(usize, data[i]) << 8) | data[i + 1];
        if (len < 2 or i + len > data.len) return Error.InvalidJpeg;

        if (marker == 0xc0 or marker == 0xc1 or marker == 0xc2 or marker == 0xc3 or
            marker == 0xc5 or marker == 0xc6 or marker == 0xc7 or marker == 0xc9 or
            marker == 0xca or marker == 0xcb or marker == 0xcd or marker == 0xce or marker == 0xcf)
        {
            if (len < 8) return Error.InvalidJpeg;
            const h = (@as(u32, data[i + 3]) << 8) | data[i + 4];
            const w = (@as(u32, data[i + 5]) << 8) | data[i + 6];
            const comps = data[i + 7];
            if (w == 0 or h == 0 or (comps != 1 and comps != 3 and comps != 4)) return Error.InvalidJpeg;
            return .{
                .kind = .jpeg,
                .width = w,
                .height = h,
                .color_space = if (comps == 1) "DeviceGray" else if (comps == 4) "DeviceCMYK" else "DeviceRGB",
                .components = comps,
                .payload = data,
            };
        }
        i += len;
    }
    return Error.InvalidJpeg;
}

fn parsePng(data: []const u8) !ImageInfo {
    const sig = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10 };
    if (data.len < 33 or !std.mem.eql(u8, data[0..8], &sig)) return Error.InvalidPng;

    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 255;
    var idat = std.ArrayList(u8).empty;
    var allocator = std.heap.page_allocator;
    var pos: usize = 8;
    while (pos + 12 <= data.len) {
        const n = be32(data[pos .. pos + 4]);
        const end = pos + 12 + @as(usize, n);
        if (end > data.len) return Error.InvalidPng;
        const typ = data[pos + 4 .. pos + 8];
        const body = data[pos + 8 .. pos + 8 + n];
        if (std.mem.eql(u8, typ, "IHDR")) {
            if (n != 13) return Error.InvalidPng;
            width = be32(body[0..4]);
            height = be32(body[4..8]);
            bit_depth = body[8];
            color_type = body[9];
        } else if (std.mem.eql(u8, typ, "IDAT")) {
            try idat.appendSlice(allocator, body);
        } else if (std.mem.eql(u8, typ, "IEND")) {
            break;
        }
        pos = end;
    }
    if (width == 0 or height == 0 or bit_depth != 8) return Error.InvalidPng;
    const colors: u8 = switch (color_type) {
        0 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => return Error.InvalidPng,
    };
    // PDF's PNG predictor consumes the zlib-compressed IDAT bytes directly.
    // Palette PNGs and non-8-bit PNGs are intentionally rejected in this first build.
    return .{
        .kind = .png,
        .width = width,
        .height = height,
        .bits = bit_depth,
        .color_space = if (colors == 1 or colors == 2) "DeviceGray" else "DeviceRGB",
        .components = colors,
        .payload = try allocator.dupe(u8, idat.items),
    };
}

fn appendFmt(list: *std.ArrayList(u8), allocator: Allocator, comptime fmt: []const u8, args: anytype) !void {
    try list.appendSlice(allocator, try std.fmt.allocPrint(allocator, fmt, args));
}

fn appendBytes(list: *std.ArrayList(u8), allocator: Allocator, bytes: []const u8) !void {
    try list.appendSlice(allocator, bytes);
}

fn makeImagesPdf(allocator: Allocator, images: []const ImageInfo) ![]u8 {
    if (images.len == 0) return Error.InvalidArguments;

    var out = std.ArrayList(u8).empty;
    var offsets = std.ArrayList(usize).empty;

    try appendBytes(&out, allocator, "%PDF-1.4\n%\xE2\xE3\xCF\xD3\n");

    // Object 1: catalog.
    try offsets.append(allocator, out.items.len);
    try appendBytes(&out, allocator, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");

    // Object 2: page tree.
    try offsets.append(allocator, out.items.len);
    try appendFmt(&out, allocator, "2 0 obj\n<< /Type /Pages /Kids [", .{});

    for (images, 0..) |_, i| {
        const page_id: usize = 3 + i * 3;
        try appendFmt(&out, allocator, "{d} 0 R ", .{page_id});
    }

    try appendFmt(&out, allocator, "] /Count {d} >>\nendobj\n", .{images.len});

    // Three objects per image: page, image data, and page content.
    for (images, 0..) |image, i| {
        const page_id: usize = 3 + i * 3;
        const image_id = page_id + 1;
        const content_id = page_id + 2;

        // Page object.
        try offsets.append(allocator, out.items.len);
        try appendFmt(&out, allocator, "{d} 0 obj\n<< /Type /Page /Parent 2 0 R " ++
            "/MediaBox [0 0 612 792] " ++
            "/Resources << /XObject << /Im0 {d} 0 R >> >> " ++
            "/Contents {d} 0 R >>\nendobj\n", .{ page_id, image_id, content_id });

        // Image object.
        try offsets.append(allocator, out.items.len);

        if (image.kind == .jpeg) {
            try appendFmt(&out, allocator, "{d} 0 obj\n<< /Type /XObject /Subtype /Image " ++
                "/Width {d} /Height {d} /ColorSpace /{s} " ++
                "/BitsPerComponent 8 /Filter /DCTDecode " ++
                "/Length {d} >>\nstream\n", .{ image_id, image.width, image.height, image.color_space, image.payload.len });
        } else {
            try appendFmt(&out, allocator, "{d} 0 obj\n<< /Type /XObject /Subtype /Image " ++
                "/Width {d} /Height {d} /ColorSpace /{s} " ++
                "/BitsPerComponent 8 /Filter /FlateDecode " ++
                "/DecodeParms << /Predictor 15 /Colors {d} " ++
                "/BitsPerComponent 8 /Columns {d} >> " ++
                "/Length {d} >>\nstream\n", .{ image_id, image.width, image.height, image.color_space, image.components, image.width, image.payload.len });
        }

        try appendBytes(&out, allocator, image.payload);
        try appendBytes(&out, allocator, "\nendstream\nendobj\n");

        // Page content object.
        const content = try std.fmt.allocPrint(
            allocator,
            "q\n612 0 0 792 0 0 cm\n/Im0 Do\nQ\n",
            .{},
        );

        try offsets.append(allocator, out.items.len);
        try appendFmt(&out, allocator, "{d} 0 obj\n<< /Length {d} >>\nstream\n", .{ content_id, content.len });
        try appendBytes(&out, allocator, content);
        try appendBytes(&out, allocator, "endstream\nendobj\n");
    }

    // Cross-reference table.
    const xref = out.items.len;
    const object_count = 3 + images.len * 3;

    try appendFmt(&out, allocator, "xref\n0 {d}\n", .{object_count});
    try appendBytes(&out, allocator, "0000000000 65535 f \n");

    for (offsets.items) |off| {
        try appendFmt(&out, allocator, "{d:0>10} 00000 n \n", .{off});
    }

    try appendFmt(&out, allocator, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ object_count, xref });

    return out.toOwnedSlice(allocator);
}

fn writeOutput(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try writeAll(io, file, bytes);
}

fn isImageFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".jpg") or
        std.mem.endsWith(u8, name, ".jpeg") or
        std.mem.endsWith(u8, name, ".png") or
        std.mem.endsWith(u8, name, ".JPG") or
        std.mem.endsWith(u8, name, ".JPEG") or
        std.mem.endsWith(u8, name, ".PNG");
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn run(io: std.Io, allocator: Allocator, args: []const [:0]const u8) !void {
    var input_dir: ?[]const u8 = null;
    var prefix: []const u8 = "";
    var output_name: []const u8 = "combined.pdf";
    var output_dir: []const u8 = ".";

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "--input-dir")) {
            i += 1;
            if (i >= args.len) return Error.InvalidArguments;
            input_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--prefix")) {
            i += 1;
            if (i >= args.len) return Error.InvalidArguments;
            prefix = args[i];
        } else if (std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= args.len) return Error.InvalidArguments;
            output_name = args[i];
        } else if (std.mem.eql(u8, arg, "--output-dir")) {
            i += 1;
            if (i >= args.len) return Error.InvalidArguments;
            output_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--help") or
            std.mem.eql(u8, arg, "-h"))
        {
            std.debug.print(
                \\Usage:
                \\  zig-document-pdf --input-dir DIR [--prefix PREFIX] [--output FILE] [--output-dir DIR]
                \\
                \\Options:
                \\  --input-dir DIR   Directory containing images
                \\  --prefix PREFIX   Only include filenames beginning with PREFIX
                \\  --output FILE     Finished PDF filename (default: combined.pdf)
                \\  --output-dir DIR  Destination directory (default: current directory)
                \\
                \\Supported images: JPG, JPEG, PNG
                \\
            , .{});
            return;
        } else {
            std.debug.print("Unknown option: {s}\n", .{arg});
            return Error.InvalidArguments;
        }
    }

    const source_path = input_dir orelse return Error.InvalidArguments;

    var dir = try std.Io.Dir.cwd().openDir(io, source_path, .{ .iterate = true });
    defer dir.close(io);

    var names = std.ArrayList([]const u8).empty;
    var iterator = dir.iterate();

    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!isImageFile(entry.name)) continue;
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;

        try names.append(allocator, try allocator.dupe(u8, entry.name));
    }

    if (names.items.len == 0) return Error.InvalidArguments;

    std.mem.sort([]const u8, names.items, {}, lessThan);

    var images = std.ArrayList(ImageInfo).empty;

    for (names.items) |name| {
        const input_path = try std.fmt.allocPrint(
            allocator,
            "{s}/{s}",
            .{ source_path, name },
        );

        const data = try readFile(io, allocator, input_path);

        const info = if (std.mem.endsWith(u8, name, ".jpg") or
            std.mem.endsWith(u8, name, ".jpeg") or
            std.mem.endsWith(u8, name, ".JPG") or
            std.mem.endsWith(u8, name, ".JPEG"))
            try parseJpeg(data)
        else
            try parsePng(data);

        try images.append(allocator, info);
        std.debug.print("Added: {s}\n", .{name});
    }

    const pdf = try makeImagesPdf(allocator, images.items);

    const output_path = try std.fmt.allocPrint(
        allocator,
        "{s}/{s}",
        .{ output_dir, output_name },
    );

    try writeOutput(io, output_path, pdf);

    std.debug.print(
        "\nFinished output: {s}\nPages: {d}\n",
        .{ output_path, images.items.len },
    );
}

pub fn main(init: std.process.Init) void {
    const allocator = init.gpa;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch {
        std.debug.print("error: cannot read arguments\n", .{});
        return;
    };

    run(init.io, allocator, args) catch |err| {
        std.debug.print("error: {s}\n", .{@errorName(err)});
        std.debug.print(
            \\Usage: zig-document-pdf OUTPUT.pdf IMAGE1.jpg [IMAGE2.jpg ...]
            \\
            \\Creates one multi-page PDF from the supplied images.
            \\Existing PDF merging and crop/rotate/reorder UI are not implemented yet.
            \\
        , .{});
    };
}
