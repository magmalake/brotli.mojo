"""Write a Brotli stream that uses every transform of the static dictionary.

    python3 test/dictionary_stream.py src/brotli/_tables.mojo OUT.br

Encoders use only some of the 121 transforms. This stream has one meta-block
per word, for every transform with the first, middle and last word of every
length. What it decodes to is for the reference decoder to say: all that is
worked out here is each result's length, which its meta-block has to give.
"""

import re
import struct
import sys

tables = open(sys.argv[1]).read()


def table(name):
    body = re.search(rf"{name}: Array\[UInt64, \d+\] = \[(.*?)\]", tables, re.S)
    words = [int(w, 16) for w in re.findall(r"0x[0-9A-F]+", body.group(1))]
    return struct.pack(f"<{len(words)}Q", *words)


rules, affixes = table("TRANSFORMS"), table("AFFIXES")
SIZE_BITS = [0] * 4 + [10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5]
COPY = [(2, 0), (3, 0), (4, 0), (5, 0), (6, 0), (7, 0), (8, 0), (9, 0), (10, 1),
        (12, 1), (14, 2), (18, 2), (22, 3)]
WINDOW = (1 << 16) - 16

bits = []


def put(value, count):
    bits.extend((value >> i) & 1 for i in range(count))


def one_symbol(symbol, alphabet):
    put(1, 2)  # a simple code
    put(0, 2)  # of one symbol, which then takes no bits
    put(symbol, (alphabet - 1).bit_length())


put(0, 1)  # a 64 KiB window
written = 0
for transform in range(121):
    prefix, kind, suffix = rules[3 * transform : 3 * transform + 3]
    cut = kind if kind < 10 else kind - 11 if kind > 11 else 0
    for length in range(4, 25):
        size = affixes[prefix] + max(0, length - cut) + affixes[suffix]
        if size == 0:
            continue
        words = 1 << SIZE_BITS[length]
        for word in (0, words // 2, words - 1):
            put(0, 1)  # not the last meta-block
            put(0, 2)  # its length in 4 nibbles
            put(size - 1, 16)
            put(0, 1)  # compressed
            put(0, 3)  # one block type of each category
            put(0, 6)  # no postfix bits, no direct distances
            put(0, 2)  # the literal context mode
            put(0, 2)  # one literal code, one distance code
            one_symbol(0, 256)
            code = max(i for i, (base, _) in enumerate(COPY) if base <= length)
            # Insert nothing, copy `length`, with a distance that is written.
            one_symbol((128 if code < 8 else 192 - 8) + code, 704)
            distance = min(WINDOW, written) + 1 + word + (transform << SIZE_BITS[length])
            # The two distance symbols of each size cover [first, first + 2^n).
            n = 1
            while distance + 3 >= 4 << n:
                n += 1
            half = (distance + 3 - (2 << n)) >> n
            one_symbol(16 + 2 * (n - 1) + half, 64)
            put(length - COPY[code][0], COPY[code][1])
            put(distance + 3 - ((2 + half) << n), n)
            written += size
put(3, 2)  # the last meta-block, empty
bits.extend([0] * (-len(bits) % 8))
with open(sys.argv[2], "wb") as f:
    f.write(bytes(sum(b << i for i, b in enumerate(bits[k : k + 8])) for k in range(0, len(bits), 8)))
