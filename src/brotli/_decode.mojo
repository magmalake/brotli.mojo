"""The Brotli decoder (RFC 7932).

A stream is a window size and a run of meta-blocks. Each says how many bytes
it decodes to, so the output is sized before a meta-block is decoded, and
everything it writes is checked against what is left of that size.
"""

from std.builtin.globals import global_constant

from ._bits import BitReader
from ._dictionary import MAX_TRANSFORMED, dictionary_word
from ._huffman import read_code, read_symbol
from ._tables import CONTEXTS

comptime _SLACK = 32
"""Room a vector copy needs past the last byte it is asked for."""
comptime _COMMANDS = 704
comptime _NO_LIMIT = Int.max

comptime _COUNT_BASE: Array[UInt16, 26] = [
    1, 5, 9, 13, 17, 25, 33, 41, 49, 65, 81, 97, 113, 145, 177, 209, 241, 305,
    369, 497, 753, 1265, 2289, 4337, 8433, 16625,
]
comptime _COUNT_BITS: Array[UInt8, 26] = [
    2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 7, 8, 9, 10, 11, 12,
    13, 24,
]


def _make_commands() -> Array[UInt64, _COMMANDS]:
    """What each insert-and-copy symbol stands for (section 5). From bit 0:
    the insert length's base (16 bits) and extra bits (8), then the copy
    length's (16 and 8)."""
    var insert_base: Array[Int, 24] = [
        0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, 34, 50, 66, 98, 130, 194, 322,
        578, 1090, 2114, 6210, 22594,
    ]
    var insert_bits: Array[Int, 24] = [
        0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14,
        24,
    ]
    var copy_base: Array[Int, 24] = [
        2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 18, 22, 30, 38, 54, 70, 102, 134,
        198, 326, 582, 1094, 2118,
    ]
    var copy_bits: Array[Int, 24] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10,
        24,
    ]
    var insert_cell: Array[Int, 11] = [0, 0, 0, 0, 8, 8, 0, 16, 8, 16, 16]
    var copy_cell: Array[Int, 11] = [0, 8, 0, 8, 0, 8, 16, 0, 16, 8, 16]
    var out = Array[UInt64, _COMMANDS](fill=0)
    for s in range(_COMMANDS):
        var i = insert_cell[s >> 6] + ((s >> 3) & 7)
        var c = copy_cell[s >> 6] + (s & 7)
        out[s] = (
            UInt64(insert_base[i])
            | (UInt64(insert_bits[i]) << 16)
            | (UInt64(copy_base[c]) << 24)
            | (UInt64(copy_bits[c]) << 40)
        )
    return out^


comptime _COMMAND_TABLE = _make_commands()


@always_inline
def _copy_match(
    dst: MutPointer[UInt8, _], op: Int, distance: Int, length: Int, cap: Int
):
    """Copy `length` bytes from `distance` back, where the two may overlap.
    `op + length <= cap` and `distance <= op` hold already."""
    # Whole vectors as long as they stay inside `cap`, single bytes after.
    var fast = max(0, min(length, cap - _SLACK - op))
    if fast > 0:
        var m = op - distance
        var k = 0
        if distance >= 16:
            while k < fast:
                dst.unsafe_store[width=16](
                    op + k, dst.unsafe_load[width=16](m + k)
                )
                k += 16
        else:
            # The bytes from `m` repeat every `distance`. Double the stretch
            # already written until it is a vector long, then copy from that
            # multiple of the period back.
            var have = distance
            while have < 16:
                dst.unsafe_store[width=16](
                    m + have, dst.unsafe_load[width=16](m)
                )
                have *= 2
            var p = m + have
            while p < op + fast:
                dst.unsafe_store[width=16](
                    p, dst.unsafe_load[width=16](p - have)
                )
                p += 16
    for k in range(op + fast, op + length):
        dst.unsafe_store(k, dst.unsafe_load(k - distance))


def _read_count(mut br: BitReader) -> Int:
    """A number from 1 to 256, in the code of section 9.2."""
    br.refill()
    if br.take(1) == 0:
        return 1
    var bits = br.take(3)
    return 1 + (1 << bits) + br.take(bits)


def _read_context_map(
    mut br: BitReader, mut out: List[UInt8], size: Int
) raises -> Int:
    """Read how many prefix codes there are, which is returned, and which of
    them each context uses, into `out` (section 7.3)."""
    out.clear()
    out.resize(size, 0)
    var codes = _read_count(br)
    if codes == 1:
        return 1
    br.refill()
    var max_run = 0
    if br.take(1) == 1:
        max_run = br.take(4) + 1
    var table = List[UInt32]()
    _ = read_code(br, table, codes + max_run)
    var i = 0
    while i < size:
        br.refill()
        var s = read_symbol(br, table.unsafe_ptr(), 0)
        if s == 0:
            i += 1
        elif s <= max_run:
            i += (1 << s) + br.take(s)
            if i > size:
                raise Error("invalid context map")
        else:
            out[i] = UInt8(s - max_run)
            i += 1
    if br.read(1) == 1:
        # Undo the move-to-front transform.
        var order = Array[UInt8, 256](fill=0)
        for k in range(256):
            order[k] = UInt8(k)
        for k in range(size):
            var at = Int(out[k])
            var value = order[at]
            out[k] = value
            while at > 0:
                order[at] = order[at - 1]
                at -= 1
            order[0] = value
    return codes


struct _Blocks(Movable):
    """The block types of one of the three categories, and how much is left of
    the current block (section 6)."""

    var types: Int
    var current: Int
    var previous: Int
    var left: Int
    var tables: List[UInt32]
    var type_code: Int
    var count_code: Int

    def __init__(out self):
        self.types = 1
        self.current = 0
        self.previous = 1
        self.left = _NO_LIMIT
        self.tables = List[UInt32]()
        self.type_code = 0
        self.count_code = 0

    def start(mut self, mut br: BitReader) raises:
        """Read this category's part of a meta-block header."""
        self.types = _read_count(br)
        self.current = 0
        self.previous = 1
        self.left = _NO_LIMIT
        if self.types > 1:
            self.tables.clear()
            self.type_code = read_code(br, self.tables, self.types + 2)
            self.count_code = read_code(br, self.tables, 26)
            self.left = self._read_left(br)

    def _read_left(self, mut br: BitReader) -> Int:
        br.refill()
        var s = read_symbol(br, self.tables.unsafe_ptr(), self.count_code)
        return Int(global_constant[_COUNT_BASE]()[s]) + br.take(
            Int(global_constant[_COUNT_BITS]()[s])
        )

    @inline(.never)
    def switch(mut self, mut br: BitReader):
        """Go on to the next block."""
        br.refill()
        var s = read_symbol(br, self.tables.unsafe_ptr(), self.type_code)
        var next: Int
        if s == 0:
            next = self.previous
        elif s == 1:
            next = self.current + 1
            if next == self.types:
                next = 0
        else:
            next = s - 2
        self.previous = self.current
        self.current = next
        self.left = self._read_left(br)


struct Decoder[origin: ImmOrigin](Movable):
    """A stream being decoded, one meta-block at a time: `next` returns how
    many bytes the next one holds, then `decode` writes them."""

    var br: BitReader[Self.origin]
    var window: Int
    var last: Bool
    """Whether the current meta-block is the last."""
    var stored: Bool
    """Whether it isn't compressed."""
    var size: Int
    var distances: Array[Int, 4]
    """The last four distances, latest first."""
    var literal_blocks: _Blocks
    var command_blocks: _Blocks
    var distance_blocks: _Blocks

    def __init__(out self, data: Span[UInt8, Self.origin]):
        self.br = BitReader(data)
        self.window = 0
        self.last = False
        self.stored = False
        self.size = 0
        self.distances = [4, 11, 15, 16]
        self.literal_blocks = _Blocks()
        self.command_blocks = _Blocks()
        self.distance_blocks = _Blocks()

    def _read_window(mut self) raises:
        """The stream header (section 9.1)."""
        var bits = 16
        if self.br.read(1) == 1:
            var n = self.br.take(3)
            if n != 0:
                bits = 17 + n
            else:
                n = self.br.take(3)
                if n == 1:
                    raise Error("invalid window size")
                bits = 17 if n == 0 else 8 + n
        self.window = (1 << bits) - 16

    def next(mut self) raises -> Optional[Int]:
        """Read meta-block headers up to one that holds data. Returns its
        size, or None at the end of the stream."""
        if self.window == 0:
            self._read_window()
        while True:
            if self.br.overrun():
                raise Error("truncated")
            if self.last:
                if not self.br.align():
                    raise Error("invalid padding")
                return None
            self.br.refill()
            self.last = self.br.take(1) == 1
            if self.last and self.br.take(1) == 1:
                continue
            var nibbles = self.br.take(2) + 4
            if nibbles == 7:
                self._skip_metadata()
                continue
            var size = self.br.take(4 * nibbles)
            if nibbles > 4 and size >> (4 * nibbles - 4) == 0:
                raise Error("invalid meta-block length")
            self.size = size + 1
            self.stored = not self.last and self.br.take(1) == 1
            if self.br.overrun():
                raise Error("truncated")
            return self.size

    def _skip_metadata(mut self) raises:
        if self.br.take(1) != 0:
            raise Error("invalid reserved bit")
        var bytes = self.br.take(2)
        var size = 0
        if bytes > 0:
            size = self.br.take(8 * bytes)
            if bytes > 1 and size >> (8 * bytes - 8) == 0:
                raise Error("invalid metadata length")
            size += 1
        if not self.br.align():
            raise Error("invalid padding")
        if not self.br.skip_bytes(size):
            raise Error("truncated")

    def decode(mut self, dst: Span[mut=True, UInt8, _], start: Int) raises:
        """Decode the meta-block `next` announced into `dst[start:]`, which
        has room for its size. `dst[:start]` is the output before it."""
        if self.stored:
            if not self.br.align():
                raise Error("invalid padding")
            guard case .some(at) = self.br.skip_bytes(self.size) else:
                raise Error("truncated")
            var from_ = self.br.src
            var to = dst.unsafe_ptr()
            var k = 0
            while k + 32 <= self.size:
                to.unsafe_store[width=32](
                    start + k, from_.unsafe_load[width=32](at + k)
                )
                k += 32
            while k < self.size:
                to.unsafe_store(start + k, from_.unsafe_load(at + k))
                k += 1
            return
        self._decode_compressed(dst, start)

    def _decode_compressed(
        mut self, dst: Span[mut=True, UInt8, _], start: Int
    ) raises:
        # The rest of the header (section 9.2).
        var br = self.br
        self.literal_blocks.start(br)
        self.command_blocks.start(br)
        self.distance_blocks.start(br)
        br.refill()
        var postfix = br.take(2)
        var direct = br.take(4) << postfix
        var modes = Array[UInt8, 256](fill=0)
        for i in range(self.literal_blocks.types):
            modes[i] = UInt8(br.read(2))
        var literal_map = List[UInt8]()
        var literal_codes = _read_context_map(
            br, literal_map, 64 * self.literal_blocks.types
        )
        var distance_map = List[UInt8]()
        var distance_codes = _read_context_map(
            br, distance_map, 4 * self.distance_blocks.types
        )
        var tables = List[UInt32](capacity=4096)
        var literal_starts = List[Int32](capacity=literal_codes)
        for _ in range(literal_codes):
            literal_starts.append(Int32(read_code(br, tables, 256)))
        var command_starts = List[Int32](capacity=self.command_blocks.types)
        for _ in range(self.command_blocks.types):
            command_starts.append(Int32(read_code(br, tables, _COMMANDS)))
        var distance_starts = List[Int32](capacity=distance_codes)
        for _ in range(distance_codes):
            distance_starts.append(
                Int32(read_code(br, tables, 16 + direct + (48 << postfix)))
            )
        if br.overrun():
            raise Error("truncated")
        # From here a context leads straight to its table.
        var literal_tables = List[Int32](capacity=len(literal_map))
        for code in literal_map:
            literal_tables.append(literal_starts[Int(code)])
        var one_table = List[Bool](capacity=self.literal_blocks.types)
        for i in range(self.literal_blocks.types):
            var same = True
            for k in range(64 * i, 64 * i + 64):
                same = same and literal_map[k] == literal_map[64 * i]
            one_table.append(same)

        var codes = tables.unsafe_ptr()
        var by_context = literal_tables.unsafe_ptr()
        ref command_table = global_constant[_COMMAND_TABLE]()
        ref context_table = global_constant[CONTEXTS]()
        var commands = Pointer(to=command_table).unsafe_bitcast[UInt64]()
        var contexts = Pointer(to=context_table).unsafe_bitcast[UInt8]()
        var out = dst.unsafe_ptr()
        var cap = len(dst)
        var op = start
        var left = self.size
        var d1 = self.distances[0]
        var d2 = self.distances[1]
        var d3 = self.distances[2]
        var d4 = self.distances[3]
        var literals_left = self.literal_blocks.left
        var literal_base = 0
        var plain = one_table[0]
        var mode = Int(modes[0]) * 512
        var command_code = Int(command_starts[0])

        while True:
            if self.command_blocks.left == 0:
                self.command_blocks.switch(br)
                command_code = Int(command_starts[self.command_blocks.current])
            self.command_blocks.left -= 1
            br.refill()
            var symbol = read_symbol(br, codes, command_code)
            var command = commands.unsafe_load(symbol)
            var insert = Int(command & 0xFFFF) + br.take(
                Int((command >> 16) & 0xFF)
            )
            br.refill()
            var length = Int((command >> 24) & 0xFFFF) + br.take(
                Int(command >> 40)
            )

            if insert > left:
                raise Error("a meta-block holds more than it said")
            left -= insert
            while insert > 0:
                if literals_left == 0:
                    self.literal_blocks.switch(br)
                    literals_left = self.literal_blocks.left
                    var kind = self.literal_blocks.current
                    literal_base = 64 * kind
                    plain = one_table[kind]
                    mode = Int(modes[kind]) * 512
                var run = min(insert, literals_left)
                insert -= run
                literals_left -= run
                var end = op + run
                if plain:
                    var code = Int(by_context.unsafe_load(literal_base))
                    while op + 3 <= end:
                        br.refill()
                        var a = read_symbol(br, codes, code)
                        var b = read_symbol(br, codes, code)
                        var c = read_symbol(br, codes, code)
                        out.unsafe_store(op, UInt8(a))
                        out.unsafe_store(op + 1, UInt8(b))
                        out.unsafe_store(op + 2, UInt8(c))
                        op += 3
                    br.refill()
                    while op < end:
                        out.unsafe_store(op, UInt8(read_symbol(br, codes, code)))
                        op += 1
                else:
                    var p1 = Int(out.unsafe_load(op - 1)) if op > 0 else 0
                    var p2 = Int(out.unsafe_load(op - 2)) if op > 1 else 0
                    while op < end:
                        br.refill()
                        for _ in range(min(3, end - op)):
                            var context = Int(
                                contexts.unsafe_load(mode + p1)
                                | contexts.unsafe_load(mode + 256 + p2)
                            )
                            p2 = p1
                            p1 = read_symbol(
                                br,
                                codes,
                                Int(
                                    by_context.unsafe_load(
                                        literal_base + context
                                    )
                                ),
                            )
                            out.unsafe_store(op, UInt8(p1))
                            op += 1
            if br.overrun():
                raise Error("truncated")
            if left == 0:
                break

            var distance = d1
            var is_new = False
            if symbol >= 128:
                if self.distance_blocks.left == 0:
                    self.distance_blocks.switch(br)
                self.distance_blocks.left -= 1
                var context = 4 * self.distance_blocks.current + min(
                    length - 2, 3
                )
                br.refill()
                var s = read_symbol(
                    br,
                    codes,
                    Int(distance_starts[Int(distance_map[context])]),
                )
                is_new = s != 0
                if s >= 16 + direct:
                    var x = s - direct - 16
                    var high = x >> postfix
                    var bits = 1 + (high >> 1)
                    var offset = ((2 + (high & 1)) << bits) - 4
                    distance = (
                        ((offset + br.take(bits)) << postfix)
                        + (x & ((1 << postfix) - 1))
                        + direct
                        + 1
                    )
                elif s >= 16:
                    distance = s - 15
                elif s >= 4:
                    # 1, 2 or 3 less or more than one of the last two.
                    distance = d1 if s < 10 else d2
                    var x = (s - 4) % 6
                    var by = 1 + (x >> 1)
                    distance += by if x & 1 else -by
                    if distance <= 0:
                        raise Error("invalid distance")
                elif s == 1:
                    distance = d2
                elif s == 2:
                    distance = d3
                elif s == 3:
                    distance = d4

            var reach = min(self.window, op)
            if distance <= reach:
                if length > left:
                    raise Error("a meta-block holds more than it said")
                _copy_match(out, op, distance, length, cap)
                if is_new:
                    d4 = d3
                    d3 = d2
                    d2 = d1
                    d1 = distance
            else:
                var word = Array[UInt8, MAX_TRANSFORMED](fill=0)
                length = dictionary_word(length, distance - reach - 1, word)
                if length < 0:
                    raise Error("invalid distance")
                if length > left:
                    raise Error("a meta-block holds more than it said")
                for k in range(length):
                    out.unsafe_store(op + k, word.unsafe_ptr().unsafe_load(k))
            op += length
            left -= length
            if left == 0:
                break

        self.distances = [d1, d2, d3, d4]
        self.br = br
