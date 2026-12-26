"""Reading a Brotli stream bit by bit, least significant bit first."""


@always_inline
def _r64(p: ImmPointer[UInt8, _], i: Int) -> UInt64:
    return (
        p.unsafe_offset(i).unsafe_bitcast[UInt64]().unsafe_load[alignment=1]()
    )


struct BitReader[origin: ImmOrigin](ImplicitlyCopyable, Movable):
    """The unread part of a stream. Past the end it reads zeros, and
    `overrun` tells: callers check that instead of every read."""

    var src: ImmPointer[UInt8, Self.origin]
    var n: Int
    var pos: Int
    """The next byte to load."""
    var buf: UInt64
    """Loaded bits; those from `have` up may be set early and mean nothing."""
    var have: Int

    def __init__(out self, data: Span[UInt8, Self.origin]):
        self.src = data.unsafe_ptr()
        self.n = len(data)
        self.pos = 0
        self.buf = 0
        self.have = 0

    @always_inline
    def refill(mut self):
        """Make at least 56 bits available."""
        if self.pos + 8 <= self.n:
            self.buf |= _r64(self.src, self.pos) << UInt64(self.have)
            self.pos += (63 - self.have) >> 3
            self.have |= 56
        else:
            self._refill_slowly()

    def _refill_slowly(mut self):
        while self.have <= 56:
            if self.pos < self.n:
                self.buf |= UInt64(self.src.unsafe_load(self.pos)) << UInt64(
                    self.have
                )
            self.pos += 1
            self.have += 8

    @always_inline
    def drop(mut self, count: Int):
        self.buf >>= UInt64(count)
        self.have -= count

    @always_inline
    def take(mut self, count: Int) -> Int:
        """The next `count` bits, which a `refill` has made available."""
        var v = Int(self.buf & ((UInt64(1) << UInt64(count)) - 1))
        self.drop(count)
        return v

    @always_inline
    def read(mut self, count: Int) -> Int:
        """The next `count` bits, at most 56."""
        self.refill()
        return self.take(count)

    @always_inline
    def overrun(self) -> Bool:
        """Whether more bits were taken than the stream has."""
        return self.pos * 8 - self.have > self.n * 8

    def align(mut self) -> Bool:
        """Skip to the next byte boundary. False if a skipped bit is set."""
        return self.take(self.have & 7) == 0

    def skip_bytes(mut self, count: Int) -> Optional[Int]:
        """From a byte boundary, skip `count` bytes and return the index of
        the first, or None if the stream has fewer left."""
        var at = self.pos - (self.have >> 3)
        if at > self.n or count > self.n - at:
            return None
        self.pos = at + count
        self.buf = 0
        self.have = 0
        return at
