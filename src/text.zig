//! Headless, deterministic UTF-8 text measurement and line breaking.
//!
//! No font, platform service, allocator or global state is hidden here. A
//! caller supplies a metrics interface and either fixed output storage or an
//! explicit allocator. Layout, caret placement, selection and software paint
//! can share the byte offsets and cluster records produced by this module.
//!
//! ## UTF-8 and clusters
//!
//! Input must be valid UTF-8; invalid input returns `error.InvalidUtf8`. A
//! cluster is a base scalar followed by trailing combining marks, variation
//! selectors, emoji modifiers and ZWJ-joined scalars (U+200D and the scalar
//! after it). A leading combining mark stands alone. This is a documented
//! grouping policy, **not** full UAX #29 grapheme segmentation: regional
//! indicator pairs, Hangul jamo sequences, Indic conjunct/virama rules and
//! emoji tag sequences are not modelled. Layout never splits a cluster.
//!
//! LF, CRLF and a lone CR are explicit line breaks; CRLF is one break. A tab is
//! one cluster with the fixed advance `tab_columns * advance(U+0020)`. Tab
//! stops are not computed from the current x position.
//!
//! ## Wrapping policy
//!
//! Lines wrap greedily at cluster boundaries to `options.max_width`. Break
//! opportunities are: after a run of spaces/tabs that follows non-whitespace
//! content; between adjacent CJK breakable clusters (`isCjkBreakable`); and
//! between clusters when a word is wider than the line. A single cluster wider
//! than `max_width` is placed alone on a line and overflows; it never loops.
//! Trailing whitespace after content hangs on the line instead of being
//! dropped: its bytes and clusters remain, but it is excluded from `Line.width`
//! so the line still fits the requested width. A whitespace-only line counts
//! all of its spaces. A cluster is never split.
//!
//! Every source byte is preserved. Concatenating `source[line.start..line.end]`
//! over all lines reproduces the input, including explicit line breaks. An
//! empty source produces one empty line; a trailing newline produces a final
//! empty line. `Line.width` is the line advance for alignment, and
//! `Layout.width` is the widest line. `Layout.height` is
//! `lines.len * effective line height`, where a positive `metrics.line_height`
//! wins and otherwise `ascent + descent` is used.
//!
//! ## Storage and lifetime
//!
//! `layout` writes into caller-provided slices and performs no allocation. It
//! returns `error.ClusterStorageFull` or `error.LineStorageFull` when those
//! slices are too small. `layoutAlloc` allocates explicitly with the supplied
//! allocator and returns an `AllocatedLayout`; call `deinit` on that value, and
//! only that value, to free both buffers. Copying an owning value is not a
//! deep clone.
//!
//! In both cases the source bytes are borrowed, not copied. The source must
//! stay alive and unchanged until the returned `Layout` (and every borrowed
//! cluster/line) is discarded. `layout` also borrows the caller's storage
//! slices, which must outlive the returned `Layout`. On error no layout is
//! returned; fixed storage may contain partially written records and owned
//! buffers are freed.
//!
//! ## Metrics callbacks
//!
//! `Metrics.measure` receives one valid UTF-8 cluster and returns its advance;
//! `Metrics.advance` receives one code point (used for the tab width). Both are
//! invoked synchronously during the call, must be deterministic for identical
//! input, and must not retain the borrowed text slice, mutate the source or
//! re-enter with the same output storage. Reentrant calls with independent
//! storage are safe because this module holds no globals. Call counts are not
//! part of the contract.

const std = @import("std");

/// Recoverable failures. `OutOfMemory` only arises from `layoutAlloc`.
pub const Error = error{
    InvalidUtf8,
    InvalidMaxWidth,
    ClusterStorageFull,
    LineStorageFull,
    OutOfMemory,
};

/// Caller-supplied metrics. `context` is passed back to both callbacks and must
/// stay valid for as long as this value is used. See the module comment for
/// callback requirements.
pub const Metrics = struct {
    context: *anyopaque,
    /// Advance of one valid UTF-8 cluster (never a line break or a tab).
    measure: *const fn (context: *anyopaque, text: []const u8) f32,
    /// Advance of one Unicode code point. Used for U+0020 when sizing tabs.
    advance: *const fn (context: *anyopaque, codepoint: u21) f32,
    ascent: f32 = 0,
    descent: f32 = 0,
    /// Positive values set the line height; otherwise ascent + descent is used.
    line_height: f32 = 0,
    /// Fixed number of space advances used for a tab.
    tab_columns: u8 = 4,
};

pub const Options = struct {
    /// Maximum line width. Must be non-negative and not NaN; infinity disables
    /// wrapping. Zero and tiny widths place each wider cluster on its own line.
    max_width: f32 = std.math.inf(f32),
};

pub const ClusterKind = enum {
    text,
    space,
    tab,
    line_break,
};

/// One unbreakable shaped unit. `text` and the byte offsets borrow the source,
/// so records are invalidated when the source is changed or freed.
pub const Cluster = struct {
    text: []const u8,
    start: usize,
    end: usize,
    width: f32,
    /// Base code point of the cluster; for a line break this is '\n' or '\r'.
    codepoint: u21,
    kind: ClusterKind,
};

pub const BreakKind = enum { none, soft, lf, crlf, cr };

/// One laid-out line. `start..content_end` excludes line-break bytes;
/// `start..end` includes them. `cluster_start..cluster_end` indexes the
/// layout's cluster slice and excludes the line-break cluster.
pub const Line = struct {
    start: usize,
    content_end: usize,
    end: usize,
    cluster_start: usize,
    cluster_end: usize,
    width: f32,
    break_kind: BreakKind,
};

/// Fixed output storage for `layout`. Only the prefix up to the returned
/// layout's lengths is initialized; the slices themselves remain caller-owned.
pub const Storage = struct {
    clusters: []Cluster,
    lines: []Line,
};

/// Borrowed layout result. `source`, `clusters` and `lines` must stay alive
/// and unchanged for as long as this value or data derived from it is used.
pub const Layout = struct {
    source: []const u8,
    clusters: []const Cluster,
    lines: []const Line,
    width: f32,
    height: f32,
    ascent: f32,
    descent: f32,
    line_height: f32,

    pub fn lineText(self: Layout, line: Line) []const u8 {
        return self.source[line.start..line.content_end];
    }

    pub fn hasHardBreak(line: Line) bool {
        return switch (line.break_kind) {
            .none, .soft => false,
            .lf, .crlf, .cr => true,
        };
    }
};

/// Owning result of `layoutAlloc`. Its buffers are owned by this value; the
/// source is still borrowed. Call `deinit` on the value at stable address and
/// do not copy ownership without a single documented cleanup authority.
pub const AllocatedLayout = struct {
    layout: Layout,
    allocator: std.mem.Allocator,
    cluster_storage: []Cluster,
    line_storage: []Line,

    pub fn deinit(self: *AllocatedLayout) void {
        if (self.cluster_storage.len != 0) self.allocator.free(self.cluster_storage);
        if (self.line_storage.len != 0) self.allocator.free(self.line_storage);
        self.cluster_storage = &.{};
        self.line_storage = &.{};
        self.layout.clusters = &.{};
        self.layout.lines = &.{};
    }
};

/// Measure and wrap `source` using only caller-provided storage. No allocation
/// occurs. See the module comment for borrowing and failure semantics.
pub fn layout(
    source: []const u8,
    metrics: Metrics,
    options: Options,
    storage: Storage,
) Error!Layout {
    var builder = Builder{
        .source = source,
        .metrics = metrics,
        .max_width = options.max_width,
        .cluster_storage = storage.clusters,
        .line_storage = storage.lines,
    };
    return buildLayout(&builder);
}

/// Measure and wrap `source` into explicitly allocated storage. The caller
/// owns the returned value and must call `deinit`. Source bytes are borrowed.
pub fn layoutAlloc(
    allocator: std.mem.Allocator,
    source: []const u8,
    metrics: Metrics,
    options: Options,
) Error!AllocatedLayout {
    var builder = Builder{
        .source = source,
        .metrics = metrics,
        .max_width = options.max_width,
        .allocator = allocator,
    };
    errdefer builder.freeOwned();
    const result = try buildLayout(&builder);
    return .{
        .layout = result,
        .allocator = allocator,
        .cluster_storage = builder.owned_clusters,
        .line_storage = builder.owned_lines,
    };
}

const Decoded = struct {
    codepoint: u21,
    len: usize,
};

fn decodeOne(source: []const u8, index: usize) Error!Decoded {
    const first = source[index];
    const len = @as(usize, @intCast(std.unicode.utf8ByteSequenceLength(first) catch return error.InvalidUtf8));
    if (len > source.len - index) return error.InvalidUtf8;
    const codepoint: u21 = if (len == 1)
        first
    else
        std.unicode.utf8Decode(source[index .. index + len]) catch return error.InvalidUtf8;
    return .{ .codepoint = codepoint, .len = len };
}

fn isVariationSelector(cp: u21) bool {
    return switch (cp) {
        0xFE00...0xFE0F, 0xE0100...0xE01EF => true,
        else => false,
    };
}

fn isEmojiModifier(cp: u21) bool {
    return cp >= 0x1F3FB and cp <= 0x1F3FF;
}

/// Common Unicode combining-mark blocks. This intentionally covers the major
/// blocks rather than the full `Mn`/`Me` categories; it is a grouping aid, not
/// a claim of complete grapheme support.
fn isCombiningMark(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F, // Combining Diacritical Marks
        0x0483...0x0489, // Cyrillic
        0x0591...0x05BD,
        0x05BF,
        0x05C1...0x05C2,
        0x05C4...0x05C5,
        0x05C7, // Hebrew
        0x0610...0x061A,
        0x064B...0x065F,
        0x0670,
        0x06D6...0x06DC,
        0x06DF...0x06E4,
        0x06E7...0x06E8,
        0x06EA...0x06ED, // Arabic
        0x0711,
        0x0730...0x074A, // Syriac
        0x07A6...0x07B0,
        0x07EB...0x07F3, // Thaana, NKo
        0x0900...0x0903,
        0x093A...0x094F,
        0x0951...0x0957,
        0x0962...0x0963, // Devanagari
        0x0981...0x0983,
        0x09BC...0x09CD,
        0x09D7,
        0x09E2...0x09E3, // Bengali
        0x0A01...0x0A03,
        0x0A3C...0x0A4D,
        0x0A51,
        0x0A70...0x0A71,
        0x0A75, // Gurmukhi
        0x0A81...0x0A83,
        0x0ABC...0x0ACD,
        0x0AE2...0x0AE3, // Gujarati
        0x0B82,
        0x0BBE...0x0BCD,
        0x0BD7, // Tamil
        0x0C00...0x0C04,
        0x0C3E...0x0C4D,
        0x0C55...0x0C56,
        0x0C62...0x0C63, // Telugu
        0x0C81...0x0C83,
        0x0CBC...0x0CCD,
        0x0CD5...0x0CD6,
        0x0CE2...0x0CE3, // Kannada
        0x0D00...0x0D03,
        0x0D3B...0x0D4D,
        0x0D57,
        0x0D62...0x0D63, // Malayalam
        0x0E31,
        0x0E34...0x0E3A,
        0x0E47...0x0E4E, // Thai
        0x0EB1,
        0x0EB4...0x0EBC,
        0x0EC8...0x0ECD, // Lao
        0x0F18...0x0F19,
        0x0F35,
        0x0F37,
        0x0F39,
        0x0F71...0x0F84,
        0x0F86...0x0F87,
        0x0F8D...0x0FBC, // Tibetan
        0x102B...0x103E,
        0x1056...0x1059,
        0x105E...0x1060,
        0x1062...0x1064,
        0x1067...0x106D,
        0x1071...0x1074,
        0x1082...0x108D,
        0x108F,
        0x109A...0x109D, // Myanmar
        0x135D...0x135F,
        0x1712...0x1714,
        0x17B4...0x17B5,
        0x17B7...0x17BD,
        0x17C6,
        0x17C9...0x17D3,
        0x17DD, // Khmer
        0x180B...0x180D,
        0x18A9,
        0x1920...0x1922,
        0x1927...0x1928,
        0x1932,
        0x1939...0x193B,
        0x1A17...0x1A18,
        0x1A55...0x1A7C,
        0x1AB0...0x1AFF, // Combining Diacritical Marks Extended-A
        0x1B00...0x1B04,
        0x1B34...0x1B44,
        0x1B6B...0x1B73,
        0x1B80...0x1B82,
        0x1BA1...0x1BAD,
        0x1BE6...0x1BF3,
        0x1C24...0x1C37,
        0x1CD0...0x1CD2,
        0x1CD4...0x1CE8,
        0x1CED,
        0x1CF4,
        0x1CF7...0x1CF9,
        0x1DC0...0x1DFF, // Combining Diacritical Marks Supplement
        0x20D0...0x20FF, // Combining Diacritical Marks for Symbols
        0x2CEF...0x2CF1,
        0x2D7F,
        0x2DE0...0x2DFF,
        0x302A...0x302F,
        0xA66F...0xA672,
        0xA674...0xA67D,
        0xA69E...0xA69F,
        0xA6F0...0xA6F1,
        0xA802,
        0xA806,
        0xA80B,
        0xA823...0xA827,
        0xA880...0xA881,
        0xA8B4...0xA8C5,
        0xA8E0...0xA8F1,
        0xA926...0xA92D,
        0xA947...0xA953,
        0xA980...0xA983,
        0xA9B3...0xA9C0,
        0xA9E5,
        0xAA29...0xAA36,
        0xAA43,
        0xAA4C...0xAA4D,
        0xAA7B...0xAA7D,
        0xAAB0,
        0xAAB2...0xAAB4,
        0xAAB7...0xAAB8,
        0xAABE...0xAABF,
        0xAAC1,
        0xAAEB...0xAAEF,
        0xAAF5...0xAAF6,
        0xABE3...0xABEA,
        0xABEC...0xABED,
        0xFB1E,
        0xFE20...0xFE2F, // Combining Half Marks
        0x10A01...0x10A0F,
        0x10A38...0x10A3F,
        0x10AE5...0x10AE6,
        0x11000...0x11002,
        0x11038...0x11046,
        0x1107F...0x11082,
        0x110B0...0x110BA,
        0x11100...0x11102,
        0x11127...0x11134,
        0x11145...0x11146,
        0x11173,
        0x11180...0x11182,
        0x111B3...0x111C0,
        0x111C9...0x111CC,
        0x1122C...0x11237,
        0x1123E,
        0x112DF...0x112EA,
        0x11300...0x11303,
        0x1133B...0x1133C,
        0x1133E...0x1134D,
        0x11357,
        0x11366...0x1136C,
        0x11370...0x11374,
        0x11435...0x11446,
        0x1145E,
        0x114B0...0x114C3,
        0x115AF...0x115C0,
        0x115DC...0x115DD,
        0x11630...0x11640,
        0x116AB...0x116B7,
        0x1171D...0x1172B,
        0x1182C...0x1183A,
        0x11930...0x1193D,
        0x1193F...0x11943,
        0x119D1...0x119DF,
        0x119E1,
        0x119E3...0x119E4,
        0x11A01...0x11A0A,
        0x11A33...0x11A39,
        0x11A3B...0x11A3E,
        0x11A47,
        0x11A51...0x11A5B,
        0x11A8A...0x11A99,
        0x11C2F...0x11C3F,
        0x11C92...0x11CA7,
        0x11CA9...0x11CB6,
        0x11D31...0x11D45,
        0x11D47,
        0x11D8A...0x11D97,
        0x11EF3...0x11EF6,
        0x16AF0...0x16AF4,
        0x16B30...0x16B36,
        0x16F4F,
        0x16F51...0x16F92,
        0x16FE4,
        0x1BC9D...0x1BC9E,
        0x1D165...0x1D169,
        0x1D16D...0x1D172,
        0x1D17B...0x1D182,
        0x1D185...0x1D18B,
        0x1D1AA...0x1D1AD,
        0x1D242...0x1D244,
        0x1DA00...0x1DA36,
        0x1DA3B...0x1DA6C,
        0x1DA75,
        0x1DA84,
        0x1DA9B...0x1DA9F,
        0x1DAA1...0x1DAAF,
        0x1E000...0x1E006,
        0x1E008...0x1E018,
        0x1E01B...0x1E021,
        0x1E023...0x1E024,
        0x1E026...0x1E02A,
        0x1E130...0x1E136,
        0x1E2EC...0x1E2EF,
        0x1E8D0...0x1E8D6,
        0x1E944...0x1E94A,
        0xE0100...0xE01EF, // Variation Selectors Supplement
        => true,
        else => false,
    };
}

/// CJK scripts for which breaks are allowed between adjacent characters.
/// Punctuation is deliberately excluded so lines do not start with CJK
/// closing punctuation through an automatic break.
fn isCjkBreakable(cp: u21) bool {
    return switch (cp) {
        0x3041...0x3096, // Hiragana letters
        0x30A1...0x30FA, // Katakana letters
        0x3400...0x4DBF, // CJK Extension A
        0x4E00...0x9FFF, // CJK Unified Ideographs
        0xAC00...0xD7A3, // Hangul syllables
        0xF900...0xFAFF, // CJK Compatibility Ideographs
        0x20000...0x2A6DF,
        0x2A700...0x2B73F,
        0x2B740...0x2B81F,
        0x2B820...0x2CEAF,
        0x2CEB0...0x2EBEF,
        0x2F800...0x2FA1F,
        0x30000...0x3134F,
        => true,
        else => false,
    };
}

const Builder = struct {
    source: []const u8,
    metrics: Metrics,
    max_width: f32,
    allocator: ?std.mem.Allocator = null,
    cluster_storage: []Cluster = &.{},
    line_storage: []Line = &.{},
    owned_clusters: []Cluster = &.{},
    owned_lines: []Line = &.{},
    cluster_count: usize = 0,
    line_count: usize = 0,

    fn appendCluster(self: *Builder, cluster: Cluster) Error!void {
        if (self.allocator) |allocator| {
            if (self.cluster_count == self.owned_clusters.len) {
                try growStorage(Cluster, allocator, &self.owned_clusters);
            }
            self.owned_clusters[self.cluster_count] = cluster;
            self.cluster_count += 1;
        } else {
            if (self.cluster_count == self.cluster_storage.len) return error.ClusterStorageFull;
            self.cluster_storage[self.cluster_count] = cluster;
            self.cluster_count += 1;
        }
    }

    fn appendLine(self: *Builder, line: Line) Error!void {
        if (self.allocator) |allocator| {
            if (self.line_count == self.owned_lines.len) {
                try growStorage(Line, allocator, &self.owned_lines);
            }
            self.owned_lines[self.line_count] = line;
            self.line_count += 1;
        } else {
            if (self.line_count == self.line_storage.len) return error.LineStorageFull;
            self.line_storage[self.line_count] = line;
            self.line_count += 1;
        }
    }

    fn clusters(self: *const Builder) []Cluster {
        if (self.allocator != null) return self.owned_clusters[0..self.cluster_count];
        return self.cluster_storage[0..self.cluster_count];
    }

    fn lines(self: *const Builder) []Line {
        if (self.allocator != null) return self.owned_lines[0..self.line_count];
        return self.line_storage[0..self.line_count];
    }

    fn freeOwned(self: *Builder) void {
        if (self.allocator) |allocator| {
            if (self.owned_clusters.len != 0) allocator.free(self.owned_clusters);
            if (self.owned_lines.len != 0) allocator.free(self.owned_lines);
        }
        self.owned_clusters = &.{};
        self.owned_lines = &.{};
        self.cluster_count = 0;
        self.line_count = 0;
    }
};

fn growStorage(comptime T: type, allocator: std.mem.Allocator, storage: *[]T) Error!void {
    const old_capacity = storage.len;
    const new_capacity = if (old_capacity == 0)
        8
    else
        std.math.mul(usize, old_capacity, 2) catch return error.OutOfMemory;
    if (old_capacity == 0) {
        storage.* = try allocator.alloc(T, new_capacity);
    } else {
        storage.* = try allocator.realloc(storage.*, new_capacity);
    }
}

fn effectiveLineHeight(metrics: Metrics) f32 {
    return if (metrics.line_height > 0) metrics.line_height else metrics.ascent + metrics.descent;
}

fn buildLayout(builder: *Builder) Error!Layout {
    if (std.math.isNan(builder.max_width) or builder.max_width < 0) return error.InvalidMaxWidth;
    try scanClusters(builder);
    const clusters = builder.clusters();
    try wrapLines(builder, clusters);
    const lines = builder.lines();

    var widest: f32 = 0;
    for (lines) |line| {
        if (line.width > widest) widest = line.width;
    }
    const line_height = effectiveLineHeight(builder.metrics);
    const height = @as(f32, @floatFromInt(lines.len)) * line_height;

    return .{
        .source = builder.source,
        .clusters = clusters,
        .lines = lines,
        .width = widest,
        .height = height,
        .ascent = builder.metrics.ascent,
        .descent = builder.metrics.descent,
        .line_height = line_height,
    };
}

fn scanClusters(builder: *Builder) Error!void {
    const source = builder.source;
    const metrics = builder.metrics;
    var index: usize = 0;
    while (index < source.len) {
        if (source[index] == '\n') {
            try builder.appendCluster(.{
                .text = source[index .. index + 1],
                .start = index,
                .end = index + 1,
                .width = 0,
                .codepoint = '\n',
                .kind = .line_break,
            });
            index += 1;
            continue;
        }
        if (source[index] == '\r') {
            const end = if (index + 1 < source.len and source[index + 1] == '\n') index + 2 else index + 1;
            try builder.appendCluster(.{
                .text = source[index..end],
                .start = index,
                .end = end,
                .width = 0,
                .codepoint = '\r',
                .kind = .line_break,
            });
            index = end;
            continue;
        }

        const base = try decodeOne(source, index);
        var end = index + base.len;
        var expecting_join = base.codepoint == 0x200D;
        while (end < source.len) {
            if (source[end] == '\n' or source[end] == '\r') break;
            const next = try decodeOne(source, end);
            const cp = next.codepoint;
            if (expecting_join) {
                if (cp == ' ' or cp == '\t') break;
                end += next.len;
                expecting_join = cp == 0x200D;
                continue;
            }
            if (cp == 0x200D) {
                end += next.len;
                expecting_join = true;
                continue;
            }
            if (isCombiningMark(cp) or isVariationSelector(cp) or isEmojiModifier(cp)) {
                end += next.len;
                continue;
            }
            break;
        }

        const text = source[index..end];
        const kind: ClusterKind = if (base.codepoint == ' ')
            .space
        else if (base.codepoint == '\t')
            .tab
        else
            .text;
        const width: f32 = if (kind == .tab)
            @as(f32, @floatFromInt(metrics.tab_columns)) * metrics.advance(metrics.context, ' ')
        else
            metrics.measure(metrics.context, text);

        try builder.appendCluster(.{
            .text = text,
            .start = index,
            .end = end,
            .width = width,
            .codepoint = base.codepoint,
            .kind = kind,
        });
        index = end;
    }
}

fn isBreakableWhitespace(cluster: Cluster) bool {
    return cluster.kind == .space or cluster.kind == .tab;
}

fn breakKindFor(text: []const u8) BreakKind {
    if (text.len == 2) return .crlf;
    return if (text[0] == '\r') .cr else .lf;
}

fn lineContentWidth(clusters: []const Cluster, start: usize, end: usize) f32 {
    var content_end = end;
    while (content_end > start and isBreakableWhitespace(clusters[content_end - 1])) {
        content_end -= 1;
    }
    if (content_end == start) content_end = end;
    var width: f32 = 0;
    for (clusters[start..content_end]) |cluster| width += cluster.width;
    return width;
}

fn wrapLines(builder: *Builder, clusters: []const Cluster) Error!void {
    const source_len = builder.source.len;
    var index: usize = 0;
    while (true) {
        const paragraph_start = index;
        while (index < clusters.len and clusters[index].kind != .line_break) : (index += 1) {}
        const paragraph_end = index;
        const newline: ?Cluster = if (index < clusters.len) clusters[index] else null;
        try wrapParagraph(builder, clusters, paragraph_start, paragraph_end, newline, source_len);
        if (newline) |nl| {
            index += 1;
            if (index >= clusters.len) {
                try builder.appendLine(.{
                    .start = nl.end,
                    .content_end = nl.end,
                    .end = nl.end,
                    .cluster_start = index,
                    .cluster_end = index,
                    .width = 0,
                    .break_kind = .none,
                });
                break;
            }
        } else {
            break;
        }
    }
}

fn wrapParagraph(
    builder: *Builder,
    clusters: []const Cluster,
    paragraph_start: usize,
    paragraph_end: usize,
    newline: ?Cluster,
    source_len: usize,
) Error!void {
    if (paragraph_start == paragraph_end) {
        const offset = if (newline) |nl| nl.start else source_len;
        const end = if (newline) |nl| nl.end else offset;
        const break_kind: BreakKind = if (newline) |nl| breakKindFor(nl.text) else .none;
        try builder.appendLine(.{
            .start = offset,
            .content_end = offset,
            .end = end,
            .cluster_start = paragraph_start,
            .cluster_end = paragraph_end,
            .width = 0,
            .break_kind = break_kind,
        });
        return;
    }

    var i = paragraph_start;
    while (i < paragraph_end) {
        var j = i;
        var running_width: f32 = 0;
        var last_break: ?usize = null;
        var seen_content = false;

        while (j < paragraph_end) {
            const cluster = clusters[j];
            const whitespace = isBreakableWhitespace(cluster);
            const next_width = running_width + cluster.width;
            if (j > i and next_width > builder.max_width) {
                // Trailing whitespace after content hangs on the current line
                // instead of starting the next line with leading spaces.
                if (!(whitespace and seen_content)) break;
            }
            running_width = next_width;

            if (whitespace) {
                if (seen_content) last_break = j + 1;
            } else {
                seen_content = true;
                if (j + 1 < paragraph_end and cluster.kind == .text and
                    clusters[j + 1].kind == .text and
                    isCjkBreakable(cluster.codepoint) and
                    isCjkBreakable(clusters[j + 1].codepoint))
                {
                    last_break = j + 1;
                }
            }
            j += 1;
        }
        if (j == i) j = i + 1; // Defensive guard: never fail to make progress.

        var line_end = j;
        var break_kind: BreakKind = .soft;
        if (j == paragraph_end) {
            line_end = paragraph_end;
            break_kind = if (newline) |nl| breakKindFor(nl.text) else .none;
        } else if (last_break) |candidate| {
            if (candidate > i and candidate <= j) line_end = candidate;
        }

        const content_end_byte = clusters[line_end - 1].end;
        var line_byte_end = content_end_byte;
        if (j == paragraph_end) {
            if (newline) |nl| line_byte_end = nl.end;
        }

        try builder.appendLine(.{
            .start = clusters[i].start,
            .content_end = content_end_byte,
            .end = line_byte_end,
            .cluster_start = i,
            .cluster_end = line_end,
            .width = lineContentWidth(clusters, i, line_end),
            .break_kind = break_kind,
        });
        i = line_end;
    }
}

/// Deterministic monospace metrics helper for tests and simple layout code.
/// Every Unicode code point advances `advance_width` cells, including
/// combining marks and ZWJ; a tab advances `tab_columns` space cells. This is a
/// predictable mock metric, not a production font. The value must remain at a
/// stable address while a `Metrics` value borrowed from `metrics()` is used.
pub const Monospace = struct {
    advance_width: f32 = 1,
    ascent: f32 = 8,
    descent: f32 = 2,
    line_height: f32 = 10,
    tab_columns: u8 = 4,

    pub fn metrics(self: *Monospace) Metrics {
        return .{
            .context = @ptrCast(self),
            .measure = measureCallback,
            .advance = advanceCallback,
            .ascent = self.ascent,
            .descent = self.descent,
            .line_height = self.line_height,
            .tab_columns = self.tab_columns,
        };
    }

    fn measureCallback(context: *anyopaque, text: []const u8) f32 {
        const self: *const Monospace = @ptrCast(@alignCast(context));
        var count: usize = 0;
        var index: usize = 0;
        while (index < text.len) {
            const decoded = decodeOne(text, index) catch break;
            index += decoded.len;
            count += 1;
        }
        return @as(f32, @floatFromInt(count)) * self.advance_width;
    }

    fn advanceCallback(context: *anyopaque, codepoint: u21) f32 {
        _ = codepoint;
        const self: *const Monospace = @ptrCast(@alignCast(context));
        return self.advance_width;
    }
};

const testing = @import("std").testing;

fn expectLine(view: Layout, index: usize, text: []const u8, width: f32, break_kind: BreakKind) !void {
    const line = view.lines[index];
    try testing.expectEqualStrings(text, view.source[line.start..line.content_end]);
    try testing.expectEqual(width, line.width);
    try testing.expect(line.break_kind == break_kind);
    if (Layout.hasHardBreak(line)) {
        try testing.expect(line.content_end < line.end);
    } else {
        try testing.expectEqual(line.content_end, line.end);
    }
}

fn expectCoverage(view: Layout) !void {
    var cluster_offset: usize = 0;
    for (view.clusters) |cluster| {
        try testing.expectEqual(cluster_offset, cluster.start);
        try testing.expect(cluster.end > cluster.start);
        try testing.expectEqualStrings(view.source[cluster.start..cluster.end], cluster.text);
        cluster_offset = cluster.end;
    }
    try testing.expectEqual(view.source.len, cluster_offset);

    var line_offset: usize = 0;
    for (view.lines) |line| {
        try testing.expectEqual(line_offset, line.start);
        try testing.expect(line.content_end >= line.start);
        try testing.expect(line.end >= line.content_end);
        try testing.expect(line.cluster_end >= line.cluster_start);
        for (view.clusters[line.cluster_start..line.cluster_end]) |cluster| {
            try testing.expect(cluster.start >= line.start and cluster.end <= line.content_end);
        }
        line_offset = line.end;
    }
    try testing.expectEqual(view.source.len, line_offset);
}

test "ascii wraps at spaces and reports byte offsets" {
    var mono = Monospace{};
    var clusters: [16]Cluster = undefined;
    var lines: [8]Line = undefined;
    const view = try layout("hello world", mono.metrics(), .{ .max_width = 5 }, .{
        .clusters = &clusters,
        .lines = &lines,
    });
    try expectCoverage(view);
    try testing.expectEqual(@as(usize, 2), view.lines.len);
    try expectLine(view, 0, "hello ", 5, .soft);
    try expectLine(view, 1, "world", 5, .none);
    try testing.expectEqual(@as(usize, 0), view.lines[0].start);
    try testing.expectEqual(@as(usize, 6), view.lines[0].content_end);
    try testing.expectEqual(@as(usize, 6), view.lines[0].end);
    try testing.expectEqual(@as(usize, 6), view.lines[1].start);
    try testing.expectEqual(@as(usize, 11), view.lines[1].content_end);
    try testing.expectEqual(@as(usize, 11), view.lines[1].end);
    try testing.expectEqual(@as(f32, 5), view.width);
    try testing.expectEqual(@as(f32, 20), view.height);
}

test "long words wrap at cluster boundaries and oversized clusters progress" {
    var mono = Monospace{};
    var clusters: [16]Cluster = undefined;
    var lines: [8]Line = undefined;
    const view = try layout("abcdefgh", mono.metrics(), .{ .max_width = 3 }, .{
        .clusters = &clusters,
        .lines = &lines,
    });
    try expectCoverage(view);
    try testing.expectEqual(@as(usize, 3), view.lines.len);
    try expectLine(view, 0, "abc", 3, .soft);
    try expectLine(view, 1, "def", 3, .soft);
    try expectLine(view, 2, "gh", 2, .none);

    var wide = Monospace{ .advance_width = 4 };
    var wide_clusters: [8]Cluster = undefined;
    var wide_lines: [8]Line = undefined;
    const wide_view = try layout("W W", wide.metrics(), .{ .max_width = 2 }, .{
        .clusters = &wide_clusters,
        .lines = &wide_lines,
    });
    try expectCoverage(wide_view);
    try testing.expectEqual(@as(usize, 2), wide_view.lines.len);
    try expectLine(wide_view, 0, "W ", 4, .soft);
    try expectLine(wide_view, 1, "W", 4, .none);
    try testing.expectEqual(@as(f32, 4), wide_view.width);

    var single_clusters: [2]Cluster = undefined;
    var single_lines: [2]Line = undefined;
    const single = try layout("W", wide.metrics(), .{ .max_width = 2 }, .{
        .clusters = &single_clusters,
        .lines = &single_lines,
    });
    try expectCoverage(single);
    try testing.expectEqual(@as(usize, 1), single.lines.len);
    try expectLine(single, 0, "W", 4, .none);
}

test "empty and whitespace-only text" {
    var mono = Monospace{};
    var empty_clusters: [0]Cluster = .{};
    var one_line: [1]Line = undefined;
    const empty = try layout("", mono.metrics(), .{}, .{
        .clusters = &empty_clusters,
        .lines = &one_line,
    });
    try expectCoverage(empty);
    try testing.expectEqual(@as(usize, 0), empty.clusters.len);
    try testing.expectEqual(@as(usize, 1), empty.lines.len);
    try expectLine(empty, 0, "", 0, .none);
    try testing.expectEqual(@as(f32, 10), empty.height);

    var space_clusters: [8]Cluster = undefined;
    var space_lines: [8]Line = undefined;
    const spaces = try layout("   ", mono.metrics(), .{ .max_width = 2 }, .{
        .clusters = &space_clusters,
        .lines = &space_lines,
    });
    try expectCoverage(spaces);
    try testing.expectEqual(@as(usize, 2), spaces.lines.len);
    try expectLine(spaces, 0, "  ", 2, .soft);
    try expectLine(spaces, 1, " ", 1, .none);

    const spaces_unwrapped = try layout("   ", mono.metrics(), .{ .max_width = 10 }, .{
        .clusters = &space_clusters,
        .lines = &space_lines,
    });
    try expectCoverage(spaces_unwrapped);
    try testing.expectEqual(@as(usize, 1), spaces_unwrapped.lines.len);
    try expectLine(spaces_unwrapped, 0, "   ", 3, .none);
}

test "explicit newlines, CRLF and lone CR" {
    var mono = Monospace{};
    var clusters: [16]Cluster = undefined;
    var lines: [8]Line = undefined;
    const view = try layout("a\nb\n", mono.metrics(), .{}, .{
        .clusters = &clusters,
        .lines = &lines,
    });
    try expectCoverage(view);
    try testing.expectEqual(@as(usize, 3), view.lines.len);
    try expectLine(view, 0, "a", 1, .lf);
    try expectLine(view, 1, "b", 1, .lf);
    try expectLine(view, 2, "", 0, .none);
    try testing.expectEqual(@as(f32, 30), view.height);

    var crlf_clusters: [16]Cluster = undefined;
    var crlf_lines: [8]Line = undefined;
    const crlf = try layout("a\r\nb", mono.metrics(), .{}, .{
        .clusters = &crlf_clusters,
        .lines = &crlf_lines,
    });
    try expectCoverage(crlf);
    try testing.expectEqual(@as(usize, 2), crlf.lines.len);
    try expectLine(crlf, 0, "a", 1, .crlf);
    try expectLine(crlf, 1, "b", 1, .none);
    try testing.expectEqual(@as(usize, 0), crlf.lines[0].start);
    try testing.expectEqual(@as(usize, 1), crlf.lines[0].content_end);
    try testing.expectEqual(@as(usize, 3), crlf.lines[0].end);
    try testing.expectEqual(@as(usize, 3), crlf.lines[1].start);

    var cr_clusters: [16]Cluster = undefined;
    var cr_lines: [8]Line = undefined;
    const cr = try layout("a\rb", mono.metrics(), .{}, .{
        .clusters = &cr_clusters,
        .lines = &cr_lines,
    });
    try expectCoverage(cr);
    try testing.expectEqual(@as(usize, 2), cr.lines.len);
    try expectLine(cr, 0, "a", 1, .cr);
    try expectLine(cr, 1, "b", 1, .none);

    var blanks_clusters: [8]Cluster = undefined;
    var blanks_lines: [8]Line = undefined;
    const blanks = try layout("\n\n", mono.metrics(), .{}, .{
        .clusters = &blanks_clusters,
        .lines = &blanks_lines,
    });
    try expectCoverage(blanks);
    try testing.expectEqual(@as(usize, 3), blanks.lines.len);
    try expectLine(blanks, 0, "", 0, .lf);
    try expectLine(blanks, 1, "", 0, .lf);
    try expectLine(blanks, 2, "", 0, .none);
}

test "CJK ideographs break between adjacent clusters" {
    var mono = Monospace{};
    var clusters: [16]Cluster = undefined;
    var lines: [8]Line = undefined;
    const view = try layout("你好世界", mono.metrics(), .{ .max_width = 2 }, .{
        .clusters = &clusters,
        .lines = &lines,
    });
    try expectCoverage(view);
    try testing.expectEqual(@as(usize, 2), view.lines.len);
    try expectLine(view, 0, "你好", 2, .soft);
    try expectLine(view, 1, "世界", 2, .none);

    var mixed_clusters: [16]Cluster = undefined;
    var mixed_lines: [8]Line = undefined;
    const mixed = try layout("日本語abc", mono.metrics(), .{ .max_width = 2 }, .{
        .clusters = &mixed_clusters,
        .lines = &mixed_lines,
    });
    try expectCoverage(mixed);
    try testing.expectEqual(@as(usize, 3), mixed.lines.len);
    try expectLine(mixed, 0, "日本", 2, .soft);
    try expectLine(mixed, 1, "語a", 2, .soft);
    try expectLine(mixed, 2, "bc", 2, .none);
}

test "combining marks, variation selectors and ZWJ clusters stay together" {
    var mono = Monospace{};
    var clusters: [8]Cluster = undefined;
    var lines: [4]Line = undefined;
    const source = "e\u{0301}x";
    const view = try layout(source, mono.metrics(), .{ .max_width = 1 }, .{
        .clusters = &clusters,
        .lines = &lines,
    });
    try expectCoverage(view);
    try testing.expectEqual(@as(usize, 2), view.clusters.len);
    try testing.expectEqual(@as(usize, 0), view.clusters[0].start);
    try testing.expectEqual(@as(usize, 3), view.clusters[0].end);
    try testing.expectEqualStrings("e\u{0301}", view.clusters[0].text);
    try testing.expectEqual(@as(f32, 2), view.clusters[0].width);
    try testing.expectEqual(@as(usize, 3), view.clusters[1].start);
    try testing.expectEqual(@as(usize, 4), view.clusters[1].end);
    try testing.expectEqual(@as(usize, 2), view.lines.len);
    try expectLine(view, 0, "e\u{0301}", 2, .soft);
    try expectLine(view, 1, "x", 1, .none);

    var emoji_clusters: [4]Cluster = undefined;
    var emoji_lines: [4]Line = undefined;
    const emoji_source = "👩\u{200D}💻\u{FE0F}";
    const emoji = try layout(emoji_source, mono.metrics(), .{ .max_width = 1 }, .{
        .clusters = &emoji_clusters,
        .lines = &emoji_lines,
    });
    try expectCoverage(emoji);
    try testing.expectEqual(@as(usize, 1), emoji.clusters.len);
    try testing.expectEqualStrings(emoji_source, emoji.clusters[0].text);
    try testing.expectEqual(@as(usize, 1), emoji.lines.len);

    var leading_clusters: [4]Cluster = undefined;
    var leading_lines: [4]Line = undefined;
    const leading = try layout("\u{0301}a", mono.metrics(), .{}, .{
        .clusters = &leading_clusters,
        .lines = &leading_lines,
    });
    try expectCoverage(leading);
    try testing.expectEqual(@as(usize, 2), leading.clusters.len);
    try testing.expectEqual(@as(usize, 0), leading.clusters[0].start);
    try testing.expectEqual(@as(usize, 2), leading.clusters[0].end);
}

test "UTF-8 byte offsets index the original source" {
    var mono = Monospace{};
    var clusters: [8]Cluster = undefined;
    var lines: [4]Line = undefined;
    const view = try layout("aé你", mono.metrics(), .{ .max_width = 2 }, .{
        .clusters = &clusters,
        .lines = &lines,
    });
    try expectCoverage(view);
    try testing.expectEqual(@as(usize, 3), view.clusters.len);
    try testing.expectEqual(@as(usize, 0), view.clusters[0].start);
    try testing.expectEqual(@as(usize, 1), view.clusters[0].end);
    try testing.expectEqual(@as(usize, 1), view.clusters[1].start);
    try testing.expectEqual(@as(usize, 3), view.clusters[1].end);
    try testing.expectEqual(@as(usize, 3), view.clusters[2].start);
    try testing.expectEqual(@as(usize, 6), view.clusters[2].end);
    try testing.expectEqual(@as(u21, 0x4F60), view.clusters[2].codepoint);
    try testing.expectEqual(@as(usize, 2), view.lines.len);
    try expectLine(view, 0, "aé", 2, .soft);
    try expectLine(view, 1, "你", 1, .none);
    try testing.expectEqual(@as(usize, 0), view.lines[0].start);
    try testing.expectEqual(@as(usize, 3), view.lines[0].content_end);
    try testing.expectEqual(@as(usize, 3), view.lines[1].start);
    try testing.expectEqual(@as(usize, 6), view.lines[1].content_end);
}

test "invalid UTF-8 and invalid max width return actionable errors" {
    var mono = Monospace{};
    var clusters: [16]Cluster = undefined;
    var lines: [8]Line = undefined;
    const invalid = [_][]const u8{
        "\xFF",
        "\xC3",
        "\xC0\xAF",
        "\xED\xA0\x80",
        "\xF4\x90\x80\x80",
        "a\xE2\x82",
        "e\xCC",
    };
    for (invalid) |bytes| {
        try testing.expectError(error.InvalidUtf8, layout(bytes, mono.metrics(), .{}, .{
            .clusters = &clusters,
            .lines = &lines,
        }));
    }
    try testing.expectError(error.InvalidMaxWidth, layout("a", mono.metrics(), .{ .max_width = -1 }, .{
        .clusters = &clusters,
        .lines = &lines,
    }));
    try testing.expectError(error.InvalidMaxWidth, layout("a", mono.metrics(), .{ .max_width = std.math.nan(f32) }, .{
        .clusters = &clusters,
        .lines = &lines,
    }));
}

test "max width zero and tiny place each wider cluster on its own line" {
    var mono = Monospace{};
    var clusters: [8]Cluster = undefined;
    var lines: [8]Line = undefined;
    const zero = try layout("abc", mono.metrics(), .{ .max_width = 0 }, .{
        .clusters = &clusters,
        .lines = &lines,
    });
    try expectCoverage(zero);
    try testing.expectEqual(@as(usize, 3), zero.lines.len);
    try expectLine(zero, 0, "a", 1, .soft);
    try expectLine(zero, 1, "b", 1, .soft);
    try expectLine(zero, 2, "c", 1, .none);

    const tiny = try layout("abc", mono.metrics(), .{ .max_width = 0.25 }, .{
        .clusters = &clusters,
        .lines = &lines,
    });
    try expectCoverage(tiny);
    try testing.expectEqual(@as(usize, 3), tiny.lines.len);
    try expectLine(tiny, 0, "a", 1, .soft);
    try expectLine(tiny, 1, "b", 1, .soft);
    try expectLine(tiny, 2, "c", 1, .none);
}

test "fixed storage exhaustion reports the missing capacity" {
    var mono = Monospace{};
    var clusters_one: [1]Cluster = undefined;
    var lines_four: [4]Line = undefined;
    try testing.expectError(error.ClusterStorageFull, layout("ab", mono.metrics(), .{}, .{
        .clusters = &clusters_one,
        .lines = &lines_four,
    }));

    var clusters_four: [4]Cluster = undefined;
    var lines_none: [0]Line = .{};
    try testing.expectError(error.LineStorageFull, layout("ab", mono.metrics(), .{}, .{
        .clusters = &clusters_four,
        .lines = &lines_none,
    }));
    try testing.expectError(error.LineStorageFull, layout("", mono.metrics(), .{}, .{
        .clusters = &clusters_four,
        .lines = &lines_none,
    }));
}

test "tabs use a fixed space-based advance" {
    var mono = Monospace{ .tab_columns = 4 };
    var clusters: [8]Cluster = undefined;
    var lines: [4]Line = undefined;
    const view = try layout("a\tb", mono.metrics(), .{}, .{
        .clusters = &clusters,
        .lines = &lines,
    });
    try expectCoverage(view);
    try testing.expectEqual(@as(usize, 3), view.clusters.len);
    try testing.expectEqual(ClusterKind.tab, view.clusters[1].kind);
    try testing.expectEqual(@as(f32, 4), view.clusters[1].width);
    try testing.expectEqual(@as(usize, 1), view.lines.len);
    try expectLine(view, 0, "a\tb", 6, .none);
}

test "multilingual text is preserved across widths and line covers source" {
    var mono = Monospace{};
    const source = "مرحبا שלום नमस्ते e\u{0301} 👋🏽 你好\tworld\r\nsecond line with words";
    const widths = [_]f32{ 0, 0.5, 1, 2, 3, 4, 7, 1000, std.math.inf(f32) };
    var clusters: [160]Cluster = undefined;
    var lines: [160]Line = undefined;
    for (widths) |max_width| {
        const view = try layout(source, mono.metrics(), .{ .max_width = max_width }, .{
            .clusters = &clusters,
            .lines = &lines,
        });
        try expectCoverage(view);
        try testing.expect(view.lines.len >= 2);
        var reconstructed: [160]u8 = undefined;
        var used: usize = 0;
        for (view.lines) |line| {
            const slice = source[line.start..line.end];
            @memcpy(reconstructed[used .. used + slice.len], slice);
            used += slice.len;
        }
        try testing.expectEqualStrings(source, reconstructed[0..used]);
        try testing.expect(view.lines[view.lines.len - 1].break_kind == .none);
    }
}

test "line height falls back to ascent plus descent" {
    var mono = Monospace{ .ascent = 7, .descent = 3, .line_height = 0 };
    var clusters: [4]Cluster = undefined;
    var lines: [4]Line = undefined;
    const view = try layout("a\nb", mono.metrics(), .{}, .{
        .clusters = &clusters,
        .lines = &lines,
    });
    try testing.expectEqual(@as(f32, 10), view.line_height);
    try testing.expectEqual(@as(f32, 20), view.height);
}

fn exerciseAllocationFailures(allocator: std.mem.Allocator) !void {
    var mono = Monospace{};
    var allocated = try layoutAlloc(allocator, "héllo 你好 world\nnext line", mono.metrics(), .{ .max_width = 4 });
    defer allocated.deinit();
    try expectCoverage(allocated.layout);
    try testing.expect(allocated.layout.lines.len > 2);
    try testing.expectEqual(@as(f32, 4), allocated.layout.width);
}

test "allocator layout unwinds allocation failure and teardown is leak free" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseAllocationFailures, .{});
}

test "allocator layout succeeds and frees both owned buffers" {
    var mono = Monospace{};
    var allocated = try layoutAlloc(testing.allocator, "", mono.metrics(), .{});
    defer allocated.deinit();
    try expectCoverage(allocated.layout);
    try testing.expectEqual(@as(usize, 1), allocated.layout.lines.len);
    try testing.expectEqual(@as(usize, 0), allocated.layout.clusters.len);
}
