"""The static dictionary: words a stream can refer to without having written
them, each in 121 variations (RFC 7932, section 8)."""

from std.builtin.globals import global_constant

from ._tables import AFFIXES, DICTIONARY, TRANSFORMS

comptime MIN_WORD = 4
comptime MAX_WORD = 24
comptime MAX_TRANSFORMED = 64
"""More than any transformed word takes: 24 bytes and two short affixes."""

comptime _UPPER_FIRST = 10
comptime _UPPER_ALL = 11

comptime _SIZE_BITS: Array[UInt8, 25] = [
    0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10,
    9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5,
]
"""By word length, log2 of how many words there are."""


def _uppercase(word: MutPointer[UInt8, _], at: Int) -> Int:
    """RFC 7932's idea of upper case, for the UTF-8 character at `at`. Returns
    its length. May touch two bytes past the word."""
    var c = word.unsafe_load(at)
    if c < 0xC0:
        if c >= 97 and c <= 122:
            word.unsafe_store(at, c ^ 32)
        return 1
    if c < 0xE0:
        word.unsafe_store(at + 1, word.unsafe_load(at + 1) ^ 32)
        return 2
    word.unsafe_store(at + 2, word.unsafe_load(at + 2) ^ 5)
    return 3


def dictionary_word(
    length: Int, reference: Int, mut out: Array[UInt8, MAX_TRANSFORMED]
) -> Int:
    """Write the word `reference` of those of `length` bytes to `out`, and
    return its size, or -1 if there is no such word."""
    if length < MIN_WORD or length > MAX_WORD:
        return -1
    ref size_bits = global_constant[_SIZE_BITS]()
    var bits = Int(size_bits[length])
    var transform = reference >> bits
    if transform >= 121:
        return -1
    var at = (reference & ((1 << bits) - 1)) * length
    for k in range(MIN_WORD, length):
        at += k << Int(size_bits[k])

    ref dictionary = global_constant[DICTIONARY]()
    ref transforms = global_constant[TRANSFORMS]()
    ref affixes = global_constant[AFFIXES]()
    var words = Pointer(to=dictionary).unsafe_bitcast[UInt8]()
    var rules = Pointer(to=transforms).unsafe_bitcast[UInt8]()
    var fixes = Pointer(to=affixes).unsafe_bitcast[UInt8]()
    var prefix = Int(rules.unsafe_load(3 * transform))
    var kind = Int(rules.unsafe_load(3 * transform + 1))
    var suffix = Int(rules.unsafe_load(3 * transform + 2))

    var dst = out.unsafe_ptr()
    var size = 0
    for i in range(Int(fixes.unsafe_load(prefix))):
        dst.unsafe_store(size, fixes.unsafe_load(prefix + 1 + i))
        size += 1
    var first = 0
    var end = length
    if kind < _UPPER_FIRST:
        end -= kind
    elif kind > _UPPER_ALL:
        first = kind - _UPPER_ALL
    var word = size
    for i in range(first, end):
        dst.unsafe_store(size, words.unsafe_load(at + i))
        size += 1
    if kind == _UPPER_FIRST:
        _ = _uppercase(dst, word)
    elif kind == _UPPER_ALL:
        while word < size:
            word += _uppercase(dst, word)
    for i in range(Int(fixes.unsafe_load(suffix))):
        dst.unsafe_store(size, fixes.unsafe_load(suffix + 1 + i))
        size += 1
    return size
