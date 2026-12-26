"""Prefix codes: reading their two forms from the stream (RFC 7932, section 3)
and turning them into lookup tables.

A table starts with 256 entries for the next 8 bits. Each is `value << 16 |
length`. For a code longer than 8 bits, `value` is instead where a second
table starts and `length` is 8 plus the bits that index it.
"""

from std.bit import bit_reverse

from ._bits import BitReader

comptime ROOT_BITS = 8
comptime MAX_ALPHABET = 704
"""The largest alphabet, insert-and-copy lengths. Distances reach 520."""
comptime _MAX_LENGTH = 15


@always_inline
def read_symbol(
    mut br: BitReader, tables: ImmPointer[UInt32, _], start: Int
) -> Int:
    """Decode a symbol. At least 15 bits must be available."""
    var e = tables.unsafe_load(start + Int(br.buf & 0xFF))
    var length = Int(e & 0xFF)
    if length > ROOT_BITS:
        var mask = (UInt64(1) << UInt64(length - ROOT_BITS)) - 1
        e = tables.unsafe_load(
            start + Int(e >> 16) + Int((br.buf >> UInt64(ROOT_BITS)) & mask)
        )
        length = Int(e & 0xFF)
    br.drop(length)
    return Int(e >> 16)


def _reverse(code: Int, length: Int) -> Int:
    return Int(bit_reverse(UInt32(code)) >> UInt32(32 - length))


def _add_table(mut tables: List[UInt32], lengths: Span[UInt8, _]) -> Int:
    """Append the table of the code with these lengths (0: symbol not used),
    and return where it starts. The code is complete, or has one symbol."""
    var counts = Array[Int, _MAX_LENGTH + 2](fill=0)
    for length in lengths:
        counts[Int(length)] += 1
    var used = len(lengths) - counts[0]
    counts[0] = 0

    var next = Array[Int, _MAX_LENGTH + 2](fill=0)
    for k in range(1, _MAX_LENGTH + 1):
        next[k + 1] = next[k] + counts[k]
    var sorted = Array[UInt16, MAX_ALPHABET](fill=0)
    for s in range(len(lengths)):
        var k = Int(lengths[s])
        if k != 0:
            sorted[next[k]] = UInt16(s)
            next[k] += 1

    var start = len(tables)
    tables.resize(start + (1 << ROOT_BITS), 0)
    if used == 1:
        for i in range(1 << ROOT_BITS):
            tables[start + i] = UInt32(sorted[0]) << 16
        return start

    var code = 0
    var at = 0
    for length in range(1, ROOT_BITS + 1):
        code <<= 1
        for _ in range(counts[length]):
            var e = (UInt32(sorted[at]) << 16) | UInt32(length)
            for i in range(
                _reverse(code, length), 1 << ROOT_BITS, 1 << length
            ):
                tables[start + i] = e
            code += 1
            at += 1

    var low = -1
    var second = 0
    var second_bits = 0
    for length in range(ROOT_BITS + 1, _MAX_LENGTH + 1):
        code <<= 1
        while counts[length] > 0:
            var bits = _reverse(code, length)
            if bits & 0xFF != low:
                # As many bits as the codes sharing these first 8 need.
                low = bits & 0xFF
                second = len(tables) - start
                second_bits = length - ROOT_BITS
                var left = 1 << second_bits
                while second_bits + ROOT_BITS < _MAX_LENGTH:
                    left -= counts[second_bits + ROOT_BITS]
                    if left <= 0:
                        break
                    second_bits += 1
                    left <<= 1
                tables.resize(len(tables) + (1 << second_bits), 0)
                tables[start + low] = (UInt32(second) << 16) | UInt32(
                    ROOT_BITS + second_bits
                )
            var e = (UInt32(sorted[at]) << 16) | UInt32(length)
            for i in range(
                bits >> ROOT_BITS, 1 << second_bits, 1 << (length - ROOT_BITS)
            ):
                tables[start + second + i] = e
            code += 1
            at += 1
            counts[length] -= 1
    return start


def _bad_code() -> Error:
    return Error("invalid prefix code")


def read_code(
    mut br: BitReader, mut tables: List[UInt32], alphabet: Int
) raises -> Int:
    """Read a prefix code over `alphabet` symbols, append its table to
    `tables` and return where it starts."""
    var storage = Array[UInt8, MAX_ALPHABET](fill=0)
    var lengths = Span(storage)[:alphabet]
    var skip = br.read(2)
    if skip == 1:
        _read_simple(br, lengths)
    else:
        _read_complex(br, lengths, skip)
    return _add_table(tables, lengths)


def _read_simple(
    mut br: BitReader, lengths: Span[mut=True, UInt8, _]
) raises:
    """One to four symbols, listed (section 3.4)."""
    var bits = 0
    while (len(lengths) - 1) >> bits != 0:
        bits += 1
    var count = br.take(2) + 1
    var symbols = Array[Int, 4](fill=0)
    for i in range(count):
        var s = br.read(bits)
        if s >= len(lengths) or lengths[s] != 0:
            raise _bad_code()
        symbols[i] = s
        lengths[s] = 1
    if count == 3:
        lengths[symbols[1]] = 2
        lengths[symbols[2]] = 2
    elif count == 4:
        if br.read(1) == 1:
            lengths[symbols[1]] = 2
            lengths[symbols[2]] = 3
            lengths[symbols[3]] = 3
        else:
            for i in range(4):
                lengths[symbols[i]] = 2


def _read_complex(
    mut br: BitReader, lengths: Span[mut=True, UInt8, _], skip: Int
) raises:
    """Code lengths, themselves coded (section 3.5)."""
    var order: Array[UInt8, 18] = [
        1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15,
    ]
    # The fixed code of the lengths of the code of the lengths, by 4 bits.
    var fixed_length: Array[UInt8, 16] = [
        2, 2, 2, 3, 2, 2, 2, 4, 2, 2, 2, 3, 2, 2, 2, 4,
    ]
    var fixed_value: Array[UInt8, 16] = [
        0, 4, 3, 2, 0, 4, 3, 1, 0, 4, 3, 2, 0, 4, 3, 5,
    ]
    var outer = Array[UInt8, 18](fill=0)
    var space = 32
    var used = 0
    for i in range(skip, 18):
        br.refill()
        var k = Int(br.buf & 15)
        br.drop(Int(fixed_length[k]))
        var length = Int(fixed_value[k])
        if length != 0:
            outer[Int(order[i])] = UInt8(length)
            space -= 32 >> length
            used += 1
            if space <= 0:
                break
    if space != 0 and used != 1:
        raise _bad_code()

    var table = List[UInt32](capacity=1 << ROOT_BITS)
    _ = _add_table(table, outer)
    var symbol = 0
    var previous = 8
    var repeated = 0
    var repeated_length = 0
    space = 1 << _MAX_LENGTH
    while symbol < len(lengths) and space > 0:
        br.refill()
        var k = read_symbol(br, table.unsafe_ptr(), 0)
        if k < 16:
            repeated = 0
            lengths[symbol] = UInt8(k)
            symbol += 1
            if k != 0:
                previous = k
                space -= (1 << _MAX_LENGTH) >> k
            continue
        # 16 repeats the last nonzero length, 17 repeats zero. One right after
        # the other of its kind extends the count instead of adding to it.
        var extra = k - 14
        var length = previous if k == 16 else 0
        if repeated_length != length:
            repeated = 0
            repeated_length = length
        var before = repeated
        if repeated > 0:
            repeated = (repeated - 2) << extra
        repeated += br.take(extra) + 3
        var more = repeated - before
        if more > len(lengths) - symbol:
            raise _bad_code()
        for _ in range(more):
            lengths[symbol] = UInt8(length)
            symbol += 1
        if length != 0:
            space -= more << (_MAX_LENGTH - length)
    if space != 0:
        raise _bad_code()
