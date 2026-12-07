const std = @import("std");

/// Linear-time PikeVM regex engine (zero catastrophic backtracking — ReDoS-safe in Cloudflare Workers).
///
/// Supported subset (covers lebop `R002` required_formats + identifier rules):
/// - Literals & escapes (`\.`, `\\`, `\t`, `\n`, `\r`, escaped metacharacters)
/// - Wildcard `.` (any byte except `\n`)
/// - Shorthand classes: `\d`, `\D`, `\w`, `\W`, `\s`, `\S`
/// - Character classes `[a-z0-9_-]` and negated `[^...]`
/// - Anchors & word boundaries: `^`, `$`, `\b`, `\B`
/// - Quantifiers: `*`, `+`, `?`, `{m}`, `{m,}`, `{m,n}`
/// - Grouping `(...)`, non-capturing `(?:...)`, alternation `|`
/// - Capture groups `$0`..`$9` + `$$` in `replaceAll`
pub const MAX_CAPTURES: usize = 10; // group 0 (whole match) + $1..$9
pub const MAX_SLOTS: usize = MAX_CAPTURES * 2;
pub const MAX_INSTS: usize = 2048;
pub const MAX_DEPTH: u16 = 64;

pub const CompileError = error{
    InvalidPattern,
    UnmatchedParen,
    UnclosedCharClass,
    InvalidQuantifier,
    PatternTooComplex,
    MaxDepthExceeded,
    OutOfMemory,
};

const CharClass = struct {
    negated: bool = false,
    bits: [32]u8 = @splat(0), // 256-bit ASCII/byte bitmap

    fn setByte(self: *CharClass, b: u8) void {
        self.bits[b >> 3] |= @as(u8, 1) << @intCast(b & 7);
    }

    fn setRange(self: *CharClass, lo: u8, hi: u8) void {
        var b: usize = lo;
        while (b <= hi) : (b += 1) self.setByte(@intCast(b));
    }

    fn matches(self: CharClass, b: u8) bool {
        const hit = (self.bits[b >> 3] & (@as(u8, 1) << @intCast(b & 7))) != 0;
        return if (self.negated) !hit else hit;
    }
};

const Inst = union(enum) {
    literal: u8,
    any_no_nl,
    class: usize, // index into Regex.classes
    assert_bol,
    assert_eol,
    assert_word_boundary: bool, // true = \b, false = \B
    save: u8,
    jmp: u16,
    split: struct { a: u16, b: u16 },
    match,
};

pub const Regex = struct {
    insts: []Inst,
    classes: []CharClass,
    num_captures: u8,

    pub fn compile(arena: std.mem.Allocator, pattern: []const u8) CompileError!Regex {
        var p = Parser{
            .arena = arena,
            .src = pattern,
            .pos = 0,
            .insts = .empty,
            .classes = .empty,
            .next_group = 1,
        };
        const outer_save = try p.emit(.{ .save = 0 });
        _ = outer_save;
        try p.parseAlternation(0);
        if (p.pos != p.src.len) return error.UnmatchedParen;
        _ = try p.emit(.{ .save = 1 });
        _ = try p.emit(.match);
        return .{
            .insts = try p.insts.toOwnedSlice(arena),
            .classes = try p.classes.toOwnedSlice(arena),
            .num_captures = @min(p.next_group, MAX_CAPTURES),
        };
    }

    pub const Match = struct {
        start: usize,
        end: usize,
        groups: [MAX_CAPTURES]?[2]usize,
    };

    const Thread = struct {
        pc: u16,
        slots: [MAX_SLOTS]?usize,
    };

    const Frame = struct {
        pc: u16,
        slots: [MAX_SLOTS]?usize,
    };

    /// Reusable PikeVM scratch state to avoid per-byte and per-match arena allocations.
    pub const Matcher = struct {
        cur: std.ArrayList(Thread) = .empty,
        next: std.ArrayList(Thread) = .empty,
        work_stack: std.ArrayList(Frame) = .empty,
        gen: []u32 = &.{},
        cur_gen: u32 = 0,

        fn ensureGen(self: *Matcher, arena: std.mem.Allocator, n_insts: usize) !void {
            if (self.gen.len < n_insts) {
                self.gen = try arena.alloc(u32, n_insts);
                @memset(self.gen, 0);
                self.cur_gen = 0;
            }
        }

        fn nextGen(self: *Matcher) u32 {
            if (self.cur_gen == std.math.maxInt(u32)) {
                @memset(self.gen, 0);
                self.cur_gen = 1;
            } else {
                self.cur_gen += 1;
            }
            return self.cur_gen;
        }
    };

    pub const ReplaceResult = struct {
        text: []const u8,
        changed: bool,
    };

    /// Find the leftmost-first match at or after `start_pos` in `text`.
    pub fn findAt(self: Regex, arena: std.mem.Allocator, text: []const u8, start_pos: usize) !?Match {
        var matcher: Matcher = .{};
        return self.findAtWithMatcher(arena, &matcher, text, start_pos);
    }

    /// Find the leftmost-first match at or after `start_pos` reusing `matcher` scratch buffers.
    pub fn findAtWithMatcher(
        self: Regex,
        arena: std.mem.Allocator,
        matcher: *Matcher,
        text: []const u8,
        start_pos: usize,
    ) !?Match {
        if (start_pos > text.len) return null;
        std.debug.assert(self.insts.len > 0);

        try matcher.ensureGen(arena, self.insts.len);
        matcher.cur.clearRetainingCapacity();
        matcher.next.clearRetainingCapacity();
        var cur_gen = matcher.nextGen();

        var best: ?Match = null;
        var sp: usize = start_pos;

        while (sp <= text.len) : (sp += 1) {
            // Unanchored leftmost search: seed a fresh start thread at each byte until a match begins.
            if (best == null) {
                var init_slots: [MAX_SLOTS]?usize = @splat(null);
                try self.addThread(arena, matcher, &matcher.cur, cur_gen, 0, &init_slots, text, sp);
            }

            if (matcher.cur.items.len == 0) {
                if (best != null) break;
                cur_gen = matcher.nextGen();
                continue;
            }

            cur_gen = matcher.nextGen();
            matcher.next.clearRetainingCapacity();

            for (matcher.cur.items) |th| {
                std.debug.assert(th.pc < self.insts.len);
                const inst = self.insts[th.pc];
                switch (inst) {
                    .match => {
                        var groups: [MAX_CAPTURES]?[2]usize = @splat(null);
                        for (0..self.num_captures) |g| {
                            const s = th.slots[g * 2];
                            const e = th.slots[g * 2 + 1];
                            if (s != null and e != null and e.? >= s.?) {
                                groups[g] = .{ s.?, e.? };
                            }
                        }
                        const m_start = th.slots[0] orelse sp;
                        const m_end = th.slots[1] orelse sp;
                        best = .{ .start = m_start, .end = m_end, .groups = groups };
                        // Leftmost-first priority: higher-priority match terminates lower-priority threads.
                        break;
                    },
                    .literal => |b| {
                        if (sp < text.len and text[sp] == b) {
                            var s_copy = th.slots;
                            try self.addThread(arena, matcher, &matcher.next, cur_gen, th.pc + 1, &s_copy, text, sp + 1);
                        }
                    },
                    .any_no_nl => {
                        if (sp < text.len and text[sp] != '\n') {
                            var s_copy = th.slots;
                            try self.addThread(arena, matcher, &matcher.next, cur_gen, th.pc + 1, &s_copy, text, sp + 1);
                        }
                    },
                    .class => |cidx| {
                        std.debug.assert(cidx < self.classes.len);
                        if (sp < text.len and self.classes[cidx].matches(text[sp])) {
                            var s_copy = th.slots;
                            try self.addThread(arena, matcher, &matcher.next, cur_gen, th.pc + 1, &s_copy, text, sp + 1);
                        }
                    },
                    else => {},
                }
            }

            std.mem.swap(std.ArrayList(Thread), &matcher.cur, &matcher.next);

            if (best != null and matcher.cur.items.len == 0) break;
        }

        return best;
    }

    fn addThread(
        self: Regex,
        arena: std.mem.Allocator,
        matcher: *Matcher,
        list: *std.ArrayList(Thread),
        cur_gen: u32,
        start_pc: u16,
        slots: *[MAX_SLOTS]?usize,
        text: []const u8,
        sp: usize,
    ) !void {
        std.debug.assert(start_pc < self.insts.len);
        std.debug.assert(matcher.gen.len >= self.insts.len);
        // Explicit reusable work stack prevents recursion stack overflow and per-byte allocations in WASM.
        matcher.work_stack.clearRetainingCapacity();
        try matcher.work_stack.append(arena, .{ .pc = start_pc, .slots = slots.* });

        while (matcher.work_stack.items.len > 0) {
            const f = matcher.work_stack.pop().?;
            std.debug.assert(f.pc < self.insts.len);
            if (matcher.gen[f.pc] == cur_gen) continue;
            matcher.gen[f.pc] = cur_gen;

            switch (self.insts[f.pc]) {
                .jmp => |target| {
                    try matcher.work_stack.append(arena, .{ .pc = target, .slots = f.slots });
                },
                .split => |s| {
                    // Push b first so a is popped first (leftmost-first priority).
                    try matcher.work_stack.append(arena, .{ .pc = s.b, .slots = f.slots });
                    try matcher.work_stack.append(arena, .{ .pc = s.a, .slots = f.slots });
                },
                .save => |slot| {
                    var ns = f.slots;
                    if (slot < MAX_SLOTS) ns[slot] = sp;
                    try matcher.work_stack.append(arena, .{ .pc = f.pc + 1, .slots = ns });
                },
                .assert_bol => {
                    if (sp == 0) try matcher.work_stack.append(arena, .{ .pc = f.pc + 1, .slots = f.slots });
                },
                .assert_eol => {
                    if (sp == text.len) try matcher.work_stack.append(arena, .{ .pc = f.pc + 1, .slots = f.slots });
                },
                .assert_word_boundary => |want_boundary| {
                    const left_word = sp > 0 and isWordByte(text[sp - 1]);
                    const right_word = sp < text.len and isWordByte(text[sp]);
                    const is_boundary = left_word != right_word;
                    if (is_boundary == want_boundary) {
                        try matcher.work_stack.append(arena, .{ .pc = f.pc + 1, .slots = f.slots });
                    }
                },
                else => {
                    try list.append(arena, .{ .pc = f.pc, .slots = f.slots });
                },
            }
        }
    }

    /// Replace all non-overlapping matches in `text` expanding `$1`..`$9`, `$0`/`$&`, and `$$`.
    /// Fast-paths non-matching inputs without allocating an output copy.
    pub fn replaceAll(
        self: Regex,
        arena: std.mem.Allocator,
        text: []const u8,
        replacement: []const u8,
    ) !ReplaceResult {
        var matcher: Matcher = .{};
        return self.replaceAllWithMatcher(arena, &matcher, text, replacement);
    }

    /// Replace all non-overlapping matches reusing `matcher` scratch buffers across calls.
    pub fn replaceAllWithMatcher(
        self: Regex,
        arena: std.mem.Allocator,
        matcher: *Matcher,
        text: []const u8,
        replacement: []const u8,
    ) !ReplaceResult {
        const first = (try self.findAtWithMatcher(arena, matcher, text, 0)) orelse {
            return .{ .text = text, .changed = false };
        };

        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(arena, text.len);
        var cur_match: ?Match = first;
        var pos: usize = 0;

        while (cur_match) |m| {
            try out.appendSlice(arena, text[pos..m.start]);
            try expandReplacement(arena, &out, text, m, replacement);

            if (m.end == m.start) {
                if (m.end < text.len) {
                    try out.append(arena, text[m.end]);
                    pos = m.end + 1;
                } else {
                    pos = text.len;
                    break;
                }
            } else {
                pos = m.end;
            }

            if (pos > text.len) break;
            cur_match = try self.findAtWithMatcher(arena, matcher, text, pos);
        }

        if (pos < text.len) {
            try out.appendSlice(arena, text[pos..]);
        }
        return .{ .text = try out.toOwnedSlice(arena), .changed = true };
    }
};

fn expandReplacement(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    m: Regex.Match,
    repl: []const u8,
) !void {
    var i: usize = 0;
    while (i < repl.len) {
        if (repl[i] == '$' and i + 1 < repl.len) {
            const next = repl[i + 1];
            if (next == '$') {
                try out.append(arena, '$');
                i += 2;
                continue;
            }
            if (next == '&') {
                try out.appendSlice(arena, text[m.start..m.end]);
                i += 2;
                continue;
            }
            if (next >= '0' and next <= '9') {
                const idx: usize = next - '0';
                if (m.groups[idx]) |span| {
                    try out.appendSlice(arena, text[span[0]..span[1]]);
                }
                i += 2;
                continue;
            }
        }
        try out.append(arena, repl[i]);
        i += 1;
    }
}

fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    pos: usize,
    insts: std.ArrayList(Inst),
    classes: std.ArrayList(CharClass),
    next_group: u8,

    fn emit(self: *Parser, inst: Inst) CompileError!u16 {
        if (self.insts.items.len >= MAX_INSTS) return error.PatternTooComplex;
        const idx: u16 = @intCast(self.insts.items.len);
        try self.insts.append(self.arena, inst);
        return idx;
    }

    fn parseAlternation(self: *Parser, depth: u16) CompileError!void {
        if (depth > MAX_DEPTH) return error.MaxDepthExceeded;
        std.debug.assert(depth <= MAX_DEPTH);

        var branch_starts: std.ArrayList(u16) = .empty;
        var branch_jumps: std.ArrayList(u16) = .empty;

        const first_start: u16 = @intCast(self.insts.items.len);
        try self.parseConcat(depth);
        if (self.pos >= self.src.len or self.src[self.pos] != '|') return;

        // Multi-branch alternation: rewrite first branch with split header cleanly by recording branches.
        const first_end: u16 = @intCast(self.insts.items.len);
        const first_insts = try self.arena.dupe(Inst, self.insts.items[first_start..first_end]);
        self.insts.shrinkRetainingCapacity(first_start);

        var branches: std.ArrayList([]Inst) = .empty;
        try branches.append(self.arena, first_insts);

        while (self.pos < self.src.len and self.src[self.pos] == '|') {
            self.pos += 1;
            const bs: u16 = @intCast(self.insts.items.len);
            try self.parseConcat(depth);
            const be: u16 = @intCast(self.insts.items.len);
            try branches.append(self.arena, try self.arena.dupe(Inst, self.insts.items[bs..be]));
            self.insts.shrinkRetainingCapacity(bs);
        }

        // Emit split chain for all branches.
        for (branches.items, 0..) |br, bi| {
            const is_last = bi + 1 == branches.items.len;
            var split_pc: u16 = 0;
            if (!is_last) {
                split_pc = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
            }
            const body_start: u16 = @intCast(self.insts.items.len);
            try branch_starts.append(self.arena, body_start);
            const delta: i32 = @as(i32, body_start) - @as(i32, first_start);
            for (br) |inst| {
                _ = try self.emit(relocateInst(inst, first_start, delta));
            }
            if (!is_last) {
                const jmp_pc = try self.emit(.{ .jmp = 0 });
                try branch_jumps.append(self.arena, jmp_pc);
                const next_split: u16 = @intCast(self.insts.items.len);
                self.insts.items[split_pc] = .{ .split = .{ .a = body_start, .b = next_split } };
            }
        }
        const after_all: u16 = @intCast(self.insts.items.len);
        for (branch_jumps.items) |jpc| {
            self.insts.items[jpc] = .{ .jmp = after_all };
        }
    }

    fn parseConcat(self: *Parser, depth: u16) CompileError!void {
        std.debug.assert(depth <= MAX_DEPTH);
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ')' or ch == '|') break;
            try self.parseAtomWithQuantifier(depth);
        }
    }

    fn parseAtomWithQuantifier(self: *Parser, depth: u16) CompileError!void {
        std.debug.assert(depth <= MAX_DEPTH);
        const atom_start: u16 = @intCast(self.insts.items.len);
        try self.parseAtom(depth);
        const atom_end: u16 = @intCast(self.insts.items.len);
        if (self.pos >= self.src.len) return;

        const q = self.src[self.pos];
        if (q == '*' or q == '+' or q == '?') {
            self.pos += 1;
            const lazy = self.pos < self.src.len and self.src[self.pos] == '?';
            if (lazy) self.pos += 1;
            try self.wrapRepeat(atom_start, atom_end, q, lazy);
        } else if (q == '{') {
            const bounds = try self.parseBraceQuantifier();
            const lazy = self.pos < self.src.len and self.src[self.pos] == '?';
            if (lazy) self.pos += 1;
            try self.expandBoundedRepeat(atom_start, atom_end, bounds.min, bounds.max, lazy);
        }
    }

    fn wrapRepeat(self: *Parser, start: u16, end: u16, kind: u8, lazy: bool) CompileError!void {
        const body = try self.arena.dupe(Inst, self.insts.items[start..end]);
        self.insts.shrinkRetainingCapacity(start);

        switch (kind) {
            '?' => {
                const sp_pc = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
                const body_start: u16 = @intCast(self.insts.items.len);
                const delta: i32 = @as(i32, body_start) - @as(i32, start);
                for (body) |inst| _ = try self.emit(relocateInst(inst, start, delta));
                const after: u16 = @intCast(self.insts.items.len);
                self.insts.items[sp_pc] = if (lazy)
                    .{ .split = .{ .a = after, .b = body_start } }
                else
                    .{ .split = .{ .a = body_start, .b = after } };
            },
            '*' => {
                const sp_pc = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
                const body_start: u16 = @intCast(self.insts.items.len);
                const delta: i32 = @as(i32, body_start) - @as(i32, start);
                for (body) |inst| _ = try self.emit(relocateInst(inst, start, delta));
                _ = try self.emit(.{ .jmp = sp_pc });
                const after: u16 = @intCast(self.insts.items.len);
                self.insts.items[sp_pc] = if (lazy)
                    .{ .split = .{ .a = after, .b = body_start } }
                else
                    .{ .split = .{ .a = body_start, .b = after } };
            },
            '+' => {
                const body_start: u16 = @intCast(self.insts.items.len);
                const delta: i32 = @as(i32, body_start) - @as(i32, start);
                for (body) |inst| _ = try self.emit(relocateInst(inst, start, delta));
                const after: u16 = @intCast(self.insts.items.len + 1);
                _ = try self.emit(if (lazy)
                    .{ .split = .{ .a = after, .b = body_start } }
                else
                    .{ .split = .{ .a = body_start, .b = after } });
            },
            else => unreachable,
        }
    }

    fn expandBoundedRepeat(self: *Parser, start: u16, end: u16, min: usize, max: ?usize, lazy: bool) CompileError!void {
        if (min > 64 or (max != null and max.? > 64)) return error.PatternTooComplex;
        const body = try self.arena.dupe(Inst, self.insts.items[start..end]);
        self.insts.shrinkRetainingCapacity(start);

        for (0..min) |_| {
            const bs: u16 = @intCast(self.insts.items.len);
            const delta: i32 = @as(i32, bs) - @as(i32, start);
            for (body) |inst| _ = try self.emit(relocateInst(inst, start, delta));
        }

        if (max) |mx| {
            for (min..mx) |_| {
                const sp_pc = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
                const bs: u16 = @intCast(self.insts.items.len);
                const delta: i32 = @as(i32, bs) - @as(i32, start);
                for (body) |inst| _ = try self.emit(relocateInst(inst, start, delta));
                const after: u16 = @intCast(self.insts.items.len);
                self.insts.items[sp_pc] = if (lazy)
                    .{ .split = .{ .a = after, .b = bs } }
                else
                    .{ .split = .{ .a = bs, .b = after } };
            }
        } else {
            const sp_pc = try self.emit(.{ .split = .{ .a = 0, .b = 0 } });
            const bs: u16 = @intCast(self.insts.items.len);
            const delta: i32 = @as(i32, bs) - @as(i32, start);
            for (body) |inst| _ = try self.emit(relocateInst(inst, start, delta));
            _ = try self.emit(.{ .jmp = sp_pc });
            const after: u16 = @intCast(self.insts.items.len);
            self.insts.items[sp_pc] = if (lazy)
                .{ .split = .{ .a = after, .b = bs } }
            else
                .{ .split = .{ .a = bs, .b = after } };
        }
    }

    fn parseBraceQuantifier(self: *Parser) CompileError!struct { min: usize, max: ?usize } {
        self.pos += 1; // skip '{'
        const min = self.parseNumber() orelse return error.InvalidQuantifier;
        if (self.pos >= self.src.len) return error.InvalidQuantifier;
        if (self.src[self.pos] == '}') {
            self.pos += 1;
            return .{ .min = min, .max = min };
        }
        if (self.src[self.pos] != ',') return error.InvalidQuantifier;
        self.pos += 1;
        if (self.pos < self.src.len and self.src[self.pos] == '}') {
            self.pos += 1;
            return .{ .min = min, .max = null };
        }
        const max = self.parseNumber() orelse return error.InvalidQuantifier;
        if (self.pos >= self.src.len or self.src[self.pos] != '}' or max < min) return error.InvalidQuantifier;
        self.pos += 1;
        return .{ .min = min, .max = max };
    }

    fn parseNumber(self: *Parser) ?usize {
        const s = self.pos;
        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
        if (self.pos == s) return null;
        return std.fmt.parseInt(usize, self.src[s..self.pos], 10) catch null;
    }

    fn parseAtom(self: *Parser, depth: u16) CompileError!void {
        std.debug.assert(depth <= MAX_DEPTH);
        std.debug.assert(self.pos < self.src.len);
        const ch = self.src[self.pos];
        switch (ch) {
            '.' => {
                self.pos += 1;
                _ = try self.emit(.any_no_nl);
            },
            '^' => {
                self.pos += 1;
                _ = try self.emit(.assert_bol);
            },
            '$' => {
                self.pos += 1;
                _ = try self.emit(.assert_eol);
            },
            '(' => {
                if (depth >= MAX_DEPTH) return error.MaxDepthExceeded;
                self.pos += 1;
                var capturing = true;
                if (self.pos + 1 < self.src.len and self.src[self.pos] == '?' and self.src[self.pos + 1] == ':') {
                    capturing = false;
                    self.pos += 2;
                } else if (self.pos < self.src.len and self.src[self.pos] == '?') {
                    // Reject unsupported lookarounds explicitly with clear compile error.
                    return error.InvalidPattern;
                }
                var group_idx: ?u8 = null;
                if (capturing and self.next_group < MAX_CAPTURES) {
                    group_idx = self.next_group;
                    self.next_group += 1;
                    _ = try self.emit(.{ .save = group_idx.? * 2 });
                }
                try self.parseAlternation(depth + 1);
                if (self.pos >= self.src.len or self.src[self.pos] != ')') return error.UnmatchedParen;
                self.pos += 1;
                if (group_idx) |g| _ = try self.emit(.{ .save = g * 2 + 1 });
            },
            '[' => try self.parseCharClass(),
            '\\' => try self.parseEscape(),
            '*', '+', '?' => return error.InvalidQuantifier,
            else => {
                self.pos += 1;
                _ = try self.emit(.{ .literal = ch });
            },
        }
    }

    fn parseEscape(self: *Parser) CompileError!void {
        self.pos += 1;
        if (self.pos >= self.src.len) return error.InvalidPattern;
        const ch = self.src[self.pos];
        self.pos += 1;
        switch (ch) {
            'b' => _ = try self.emit(.{ .assert_word_boundary = true }),
            'B' => _ = try self.emit(.{ .assert_word_boundary = false }),
            'd', 'D', 'w', 'W', 's', 'S' => {
                var cc = CharClass{};
                addShorthand(&cc, ch);
                const cidx = self.classes.items.len;
                try self.classes.append(self.arena, cc);
                _ = try self.emit(.{ .class = cidx });
            },
            'n' => _ = try self.emit(.{ .literal = '\n' }),
            'r' => _ = try self.emit(.{ .literal = '\r' }),
            't' => _ = try self.emit(.{ .literal = '\t' }),
            else => _ = try self.emit(.{ .literal = ch }),
        }
    }

    fn parseCharClass(self: *Parser) CompileError!void {
        self.pos += 1; // skip '['
        var cc = CharClass{};
        if (self.pos < self.src.len and self.src[self.pos] == '^') {
            cc.negated = true;
            self.pos += 1;
        }
        var first = true;
        while (self.pos < self.src.len) {
            if (!first and self.src[self.pos] == ']') {
                self.pos += 1;
                const cidx = self.classes.items.len;
                try self.classes.append(self.arena, cc);
                _ = try self.emit(.{ .class = cidx });
                return;
            }
            first = false;
            if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                const esc = self.src[self.pos + 1];
                self.pos += 2;
                switch (esc) {
                    'd', 'D', 'w', 'W', 's', 'S' => addShorthand(&cc, esc),
                    'n' => cc.setByte('\n'),
                    'r' => cc.setByte('\r'),
                    't' => cc.setByte('\t'),
                    else => cc.setByte(esc),
                }
                continue;
            }
            const lo = self.src[self.pos];
            self.pos += 1;
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] != ']') {
                const hi = self.src[self.pos + 1];
                if (hi < lo) return error.InvalidPattern;
                cc.setRange(lo, hi);
                self.pos += 2;
            } else {
                cc.setByte(lo);
            }
        }
        return error.UnclosedCharClass;
    }
};

fn addShorthand(cc: *CharClass, kind: u8) void {
    switch (kind) {
        'd' => cc.setRange('0', '9'),
        'D' => {
            var tmp = CharClass{};
            tmp.setRange('0', '9');
            for (0..256) |b| if (!tmp.matches(@intCast(b))) cc.setByte(@intCast(b));
        },
        'w' => {
            cc.setRange('a', 'z');
            cc.setRange('A', 'Z');
            cc.setRange('0', '9');
            cc.setByte('_');
        },
        'W' => {
            for (0..256) |b| if (!isWordByte(@intCast(b))) cc.setByte(@intCast(b));
        },
        's' => {
            cc.setByte(' ');
            cc.setByte('\t');
            cc.setByte('\n');
            cc.setByte('\r');
            cc.setByte(0x0b);
            cc.setByte(0x0c);
        },
        'S' => {
            for (0..256) |b| if (!std.ascii.isWhitespace(@intCast(b))) cc.setByte(@intCast(b));
        },
        else => unreachable,
    }
}

fn relocateInst(inst: Inst, base: u16, delta: i32) Inst {
    return switch (inst) {
        .jmp => |t| .{ .jmp = if (t >= base) @intCast(@as(i32, t) + delta) else t },
        .split => |s| .{ .split = .{
            .a = if (s.a >= base) @intCast(@as(i32, s.a) + delta) else s.a,
            .b = if (s.b >= base) @intCast(@as(i32, s.b) + delta) else s.b,
        } },
        else => inst,
    };
}

test "PikeVM regex handles R002 capture replacements, alternation, and ReDoS inputs" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // README example R002: `\bpr-(\d+)\b` -> `[#$1]`
    const re = try Regex.compile(arena, "\\bpr-(\\d+)\\b");
    const r = try re.replaceAll(arena, "Merged pr-42 and pr-108 (not xpr-9)", "[#$1]");
    try std.testing.expect(r.changed);
    try std.testing.expectEqualStrings("Merged [#42] and [#108] (not xpr-9)", r.text);

    // Alternation + bounded quantifier
    const re2 = try Regex.compile(arena, "(?:foo|bar)-[A-Z]{2,3}");
    const m2 = try re2.findAt(arena, "xx bar-XY yy", 0);
    try std.testing.expect(m2 != null);
    try std.testing.expectEqualStrings("bar-XY", "xx bar-XY yy"[m2.?.start..m2.?.end]);

    // Classic ReDoS evil pattern runs instantaneously in linear time!
    const redos = try Regex.compile(arena, "(a+)+b");
    const m3 = try redos.findAt(arena, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaac", 0);
    try std.testing.expect(m3 == null);
}

test "PikeVM replaceAll on 64 KiB input stays strictly bounded in arena memory" {
    const gpa = std.testing.allocator;
    const chunk = "Reviewed changelog entry and merged pr-42 alongside unrelated notes.\n";
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    while (big.items.len < 64 * 1024) {
        try big.appendSlice(gpa, chunk);
    }

    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const re = try Regex.compile(arena, "\\bpr-(\\d+)\\b");
    const res = try re.replaceAll(arena, big.items, "[#$1]");
    try std.testing.expect(res.changed);
    try std.testing.expect(std.mem.find(u8, res.text, "pr-42") == null);
    try std.testing.expect(std.mem.find(u8, res.text, "[#42]") != null);

    // Non-matching pass fast-paths without allocating an output copy.
    const unchanged = try re.replaceAll(arena, res.text, "[#$1]");
    try std.testing.expect(!unchanged.changed);
    try std.testing.expectEqual(res.text.ptr, unchanged.text.ptr);

    // Reusable Matcher scratch keeps arena capacity well under 2 MiB (was >150 MiB before).
    try std.testing.expect(arena_impl.queryCapacity() < 2 * 1024 * 1024);
}

test "PikeVM compiler enforces MAX_DEPTH on deeply nested groups" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // 500 nested non-capturing groups must fail cleanly with MaxDepthExceeded without stack overflow.
    var non_cap: std.ArrayList(u8) = .empty;
    for (0..500) |_| try non_cap.appendSlice(arena, "(?:");
    try non_cap.append(arena, 'a');
    for (0..500) |_| try non_cap.append(arena, ')');
    try std.testing.expectError(error.MaxDepthExceeded, Regex.compile(arena, non_cap.items));

    // 500 nested capturing groups must also fail cleanly with MaxDepthExceeded.
    var cap: std.ArrayList(u8) = .empty;
    for (0..500) |_| try cap.append(arena, '(');
    try cap.append(arena, 'a');
    for (0..500) |_| try cap.append(arena, ')');
    try std.testing.expectError(error.MaxDepthExceeded, Regex.compile(arena, cap.items));

    // Moderate nesting well within MAX_DEPTH compiles and matches accurately.
    var ok_pat: std.ArrayList(u8) = .empty;
    for (0..16) |_| try ok_pat.appendSlice(arena, "(?:");
    try ok_pat.append(arena, 'a');
    for (0..16) |_| try ok_pat.append(arena, ')');
    const re = try Regex.compile(arena, ok_pat.items);
    const m = try re.findAt(arena, "zza", 0);
    try std.testing.expect(m != null);
    try std.testing.expectEqual(@as(usize, 2), m.?.start);
    try std.testing.expectEqual(@as(usize, 3), m.?.end);
}
