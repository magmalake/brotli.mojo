"""Driver for test/cli_test.sh, which checks the decoder against streams from
the `brotli` command-line tool (the reference implementation).

    cli-check gen DIR          inputs in DIR
    cli-check check LIST       every "stream raw" pair of LIST decodes to raw
                               through all three decompress functions
    cli-check corrupt STREAM.. cuts of each stream raise (every cut of one
                               up to 4 KB, 4096 of a longer one), and damaged
                               ones raise or decode but never write outside
                               the output

It exits non-zero on the first mismatch, naming it.
"""

from std.sys import argv
from brotli import decompress, decompress_into, decompress_unsized

comptime GUARD = 64
comptime GUARD_BYTE: UInt8 = 0xA5


def _load(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _save(path: String, data: Span[UInt8, _]) raises:
    with open(path, "w") as f:
        f.write_bytes(data)


def _same(a: Span[UInt8, _], b: Span[UInt8, _]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct _Lcg(Movable):
    var s: UInt64

    def __init__(out self, seed: UInt64):
        self.s = seed

    def next(mut self, below: Int) -> Int:
        self.s = self.s * 6364136223846793005 + 1442695040888963407
        return Int(self.s >> 33) % below


def _noise(n: Int) -> List[UInt8]:
    var rng = _Lcg(3)
    var out = List[UInt8](capacity=n)
    for _ in range(n):
        out.append(UInt8(rng.next(256)))
    return out^


def _periods(n: Int) -> List[UInt8]:
    """Runs of every period from 1 to 40, so every overlapping copy."""
    var rng = _Lcg(5)
    var out = List[UInt8](capacity=n + 700)
    while len(out) < n:
        var period = 1 + rng.next(40)
        for _ in range(period):
            out.append(UInt8(rng.next(256)))
        for _ in range(rng.next(600)):
            out.append(out[len(out) - period])
        for _ in range(rng.next(40)):
            out.append(UInt8(rng.next(256)))
    out.resize(n, 0)
    return out^


def _integers(n: Int) -> List[UInt8]:
    """Increasing 64-bit integers, as in a timestamp column."""
    var rng = _Lcg(9)
    var value = 1700000000000
    var out = List[UInt8](capacity=n + 8)
    while len(out) < n:
        value += rng.next(2000)
        for k in range(8):
            out.append(UInt8((value >> (8 * k)) & 0xFF))
    out.resize(n, 0)
    return out^


def _gen(dir: String) raises:
    for n in [0, 1, 2, 5, 16, 100]:
        _save(String(dir, "/noise-", n, ".raw"), _noise(n))
        _save(
            String(dir, "/zeros-", n, ".raw"), List[UInt8](length=n, fill=0)
        )
    _save(dir + "/noise.raw", _noise(300000))
    _save(dir + "/periods.raw", _periods(700000))
    _save(dir + "/integers.raw", _integers(700000))
    _save(dir + "/zeros.raw", List[UInt8](length=20000000, fill=0))


def _check(list_path: String) raises:
    var n = 0
    var text = String(from_utf8_lossy=_load(list_path))
    for line in text.splitlines():
        var parts = line.split(" ")
        var stream = _load(String(parts[0]))
        var raw = _load(String(parts[1]))
        if not _same(decompress(stream, len(raw)), raw):
            raise Error("decompress differs: ", parts[0])
        if not _same(decompress_unsized(stream), raw):
            raise Error("decompress_unsized differs: ", parts[0])
        var out = List[UInt8](length=len(raw) + 100, fill=0)
        var written = decompress_into(stream, Span(out))
        if not _same(Span(out)[:written], raw):
            raise Error("decompress_into differs: ", parts[0])
        n += 1
    print("cli-check:", n, "streams decoded")


def _guarded(stream: Span[UInt8, _], size: Int) raises -> Int:
    """Decode into `size` bytes between two guards, and check them. Returns
    the bytes written, or -1 if the stream was refused."""
    var out = List[UInt8](length=size + 2 * GUARD, fill=GUARD_BYTE)
    var written: Int
    try:
        written = decompress_into(stream, Span(out)[GUARD : GUARD + size])
    except:
        written = -1
    for k in range(GUARD):
        if out[k] != GUARD_BYTE or out[GUARD + size + k] != GUARD_BYTE:
            raise Error("wrote outside the output")
    if written > size:
        raise Error("claims more than the output holds")
    return written


def _corrupt(path: String) raises:
    var stream = _load(path)
    var size = len(decompress_unsized(stream))
    # Exactly sized heap copies, so that a sanitizer sees any overread.
    for cut in range(0, len(stream), 1 + len(stream) // 4096):
        var tight = List[UInt8](capacity=cut)
        tight.extend(Span(stream)[:cut])
        if _guarded(tight, size) != -1:
            raise Error("cut at ", cut, " decodes: ", path)
    if size > 0 and _guarded(stream, size - 1) != -1:
        raise Error("fits in too small an output: ", path)
    var rng = _Lcg(UInt64(size))
    var refused = 0
    var rounds = 20000 if size < 100000 else 2000
    for _ in range(rounds):
        var tight = List[UInt8](capacity=len(stream))
        tight.extend(Span(stream))
        for _ in range(1 + rng.next(3)):
            # Half of them near the front, where the headers are.
            var reach = len(tight) if rng.next(2) == 0 else min(len(tight), 60)
            tight[rng.next(reach)] ^= UInt8(1 << rng.next(8))
        if _guarded(tight, size) < 0:
            refused += 1
    print("cli-check:", rounds, "damaged streams,", refused, "refused:", path)


def main() raises:
    var args = argv()
    var mode = String(args[1])
    if mode == "gen":
        _gen(String(args[2]))
    elif mode == "check":
        _check(String(args[2]))
    elif mode == "corrupt":
        for i in range(2, len(args)):
            _corrupt(String(args[i]))
    else:
        raise Error("unknown mode ", mode)
