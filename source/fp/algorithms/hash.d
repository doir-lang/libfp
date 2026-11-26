/// Hashing bytes: MurmurHash3 (`hashBytes`), FNV-1a (`hashShortBytes`), and chaining (`chainStart`, `combine`).
/// Every hash is a `ulong` and cannot fail.
///
/// Examples:
/// ---
/// assert(hashBytes("abc") != hashBytes("abd"));
/// assert(hashShortBytes("a") == 0xAF63DC4C8601EC8C);
/// assert(combine(chainStart, 1) != combine(chainStart, 2));
/// ---
module fp.algorithms.hash;

static import core.bitop;
static import core.stdc.string;


@nogc nothrow:


/// The 64-bit FNV prime that `combine` multiplies by.
///
/// Examples:
/// ---
/// assert(combine(0, 1) == fnvPrime);
/// ---
enum ulong fnvPrime = 1_099_511_628_211UL;

/// The hash `combine` chains start from: the FNV-1a offset basis, so a chain of `combine` over bytes computes FNV-1a.
///
/// Examples:
/// ---
/// assert(hashShortBytes!ubyte(null) == chainStart);
/// ---
enum ulong chainStart = 14_695_981_039_346_656_037UL;

/// The 64-bit FNV-1a hash of the bytes of `data`, a slice of scalars, matching reference FNV-1a values on every host.
/// It reads one byte at a time, so it suits short inputs; use `hashBytes` for long ones.
/// It cannot fail.
///
/// Params:
///   data = Slice of scalar values whose raw bytes are hashed.
///
/// Returns: 64-bit FNV-1a hash of `data`'s bytes.
///
/// Examples:
/// ---
/// ubyte[2] forward = [1, 2];
/// ubyte[2] reversed = [2, 1];
/// assert(hashShortBytes(forward[]) != hashShortBytes(reversed[]));
/// assert(hashShortBytes("a") == hashShortBytes(cast(const(ubyte)[]) "a"));
/// assert(hashShortBytes("a") == 0xAF63DC4C8601EC8C);
/// ---
ulong hashShortBytes(T)(const(T)[] data) @trusted if (__traits(isScalar, T)) {
	ulong hash = chainStart;
	foreach (byte_; cast(const(ubyte)[]) data)
		hash = combine(hash, byte_);
	return hash;
}

/// Folds `value` into `hash`, one FNV-1a step over a whole word rather than a byte, for a hash chained over several values.
/// A multiply carries bits only upward, so high bits of `value` never reach the low bits of the result; pass the result through `hashBytes` if they must.
/// It cannot fail.
///
/// Params:
///   hash = Running 64-bit FNV-1a hash state.
///   value = 64-bit word folded into `hash`.
///
/// Returns: Updated 64-bit hash.
///
/// Examples:
/// ---
/// assert(combine(combine(0, 1), 2) != combine(combine(0, 2), 1));
/// ---
pragma(inline, true)
ulong combine(ulong hash, ulong value) {
	return (hash ^ value) * fnvPrime;
}

/// The first 64 bits of MurmurHash3_x64_128 of the bytes of `data`, a slice of scalars, with `seed`, matching the reference implementation on every host.
/// It reads sixteen bytes at a time, so it is faster than `hashShortBytes` over long inputs, and its result is well mixed in its top bits as well as its bottom ones.
/// It cannot fail.
///
/// Params:
///   data = Slice of scalar values whose raw bytes are hashed.
///   seed = Hash seed; different seeds give unrelated hashes of the same bytes.
///
/// Returns: Lower 64 bits of MurmurHash3_x64_128 over `data`'s bytes.
///
/// Examples:
/// ---
/// assert(hashBytes(cast(const(ubyte)[]) "hello") == 0xCBD8A7B341BD9B02);
/// assert(hashBytes(cast(const(ubyte)[]) "abc") != hashBytes(cast(const(ubyte)[]) "abd"));
/// assert(hashBytes(cast(const(ubyte)[]) "abc", 1) != hashBytes(cast(const(ubyte)[]) "abc", 2));
/// assert(hashBytes("abc") == hashBytes(cast(const(ubyte)[]) "abc"));
/// ---
ulong hashBytes(T)(const(T)[] data, uint seed = 0) @trusted if (__traits(isScalar, T)) {
	const bytes = cast(const(ubyte)[]) data;
	enum ulong c1 = 0x87c37b91114253d5;
	enum ulong c2 = 0x4cf5ad432745937f;

	ulong h1 = seed, h2 = seed;
	immutable tailStart = bytes.length & ~size_t(15);
	assert(tailStart <= bytes.length, "the whole blocks lie within the bytes");
	assert(bytes.length - tailStart < 16, "the tail is shorter than a block");
	for (size_t i = 0; i < tailStart; i += 16) {
		immutable k1 = core.bitop.rol(loadLittleEndian(bytes[i .. i + 8]) * c1, 31) * c2;
		h1 = (core.bitop.rol(h1 ^ k1, 27) + h2) * 5 + 0x52dce729;
		immutable k2 = core.bitop.rol(loadLittleEndian(bytes[i + 8 .. i + 16]) * c2, 33) * c1;
		h2 = (core.bitop.rol(h2 ^ k2, 31) + h1) * 5 + 0x38495ab5;
	}

	const tail = bytes[tailStart .. $];
	if (tail.length > 8) h2 ^= core.bitop.rol(loadLittleEndian(tail[8 .. $]) * c2, 33) * c1;
	if (tail.length > 0) h1 ^= core.bitop.rol(loadLittleEndian(tail[0 .. tail.length < 8 ? tail.length : 8]) * c1, 31) * c2;

	h1 ^= bytes.length;
	h2 ^= bytes.length;
	h1 += h2;
	h2 += h1;
	h1 = finalMix(h1);
	h2 = finalMix(h2);
	return h1 + h2;
}


// --- helpers ---------------------------------------------------------------

// Reads up to eight bytes as a little-endian word, zero-extended, whatever the host's byte order.
pragma(inline, true)
private ulong loadLittleEndian(const(ubyte)[] bytes) @trusted {
	assert(bytes.length <= ulong.sizeof, "at most a word's bytes are read");
	assert(bytes.ptr !is null || bytes.length == 0, "non-empty byte slice has a non-null pointer");

	ulong word = 0;
	core.stdc.string.memcpy(&word, bytes.ptr, bytes.length);
	version(BigEndian) word = core.bitop.bswap(word);
	return word;
}

pragma(inline, true)
private ulong finalMix(ulong mixed) {
	mixed ^= mixed >> 33;
	mixed *= 0xff51afd7ed558ccd;
	mixed ^= mixed >> 33;
	mixed *= 0xc4ceb9fe1a85ec53;
	return mixed ^ (mixed >> 33);
}


// --- tests -------------------------------------------------------------------

@system unittest {
	ubyte[3] first = [1, 2, 3];
	ubyte[3] same = [1, 2, 3];
	ubyte[3] reversed = [3, 2, 1];

	assert(hashShortBytes(first[]) == hashShortBytes(same[]), "equal bytes hash alike");
	assert(hashShortBytes(first[]) != hashShortBytes(reversed[]), "byte order changes the hash");

	// Reference FNV-1a of the bytes 01 00 00 00 02 00 00 00, the same on every host.
	int[2] ints = [1, 2];
	version(LittleEndian) assert(hashShortBytes(ints[]) == 0xC9C28939C99668C6, "the hash matches reference FNV-1a");
	assert(hashShortBytes!ubyte(null) == chainStart, "no bytes hash to the offset basis");

	// A combine is one FNV-1a step over a word, so chaining it over bytes from `chainStart` is FNV-1a.
	assert(combine(0x10, 0x01) == 0x11 * fnvPrime, "combine XORs then multiplies by the prime");
	ulong chained = chainStart;
	foreach (byte_; cast(const(ubyte)[]) ints[])
		chained = combine(chained, byte_);
	assert(chained == hashShortBytes(ints[]), "combining byte by byte is FNV-1a");
}

@system unittest {
	ubyte[17] zeros = 0;
	foreach (shorter; 0 .. zeros.length) {
		foreach (longer; shorter + 1 .. zeros.length)
			assert(hashBytes(zeros[0 .. shorter]) != hashBytes(zeros[0 .. longer]), "the length enters the hash");
	}
	assert(hashBytes(cast(const(ubyte)[]) "abcdefgh1") != hashBytes(cast(const(ubyte)[]) "abcdefgh2"), "a byte in the tail's second word changes the hash");
	// MurmurHash3_x64_128's first word, covering an empty input, a tail in each word, a whole block, blocks with a tail, and seeds.
	assert(hashBytes!ubyte(null) == 0, "no bytes with seed 0 hash to 0");
	assert(hashBytes(cast(const(ubyte)[]) "foo") == 0xE271865701F54561, "\"foo\" hashes to MurmurHash3's reference digest");
	assert(hashBytes(cast(const(ubyte)[]) "interned text") == 0x3AEF0836FCDACE9A, "\"interned text\" hashes to MurmurHash3's reference digest");
	assert(hashBytes(cast(const(ubyte)[]) "abcdefgh12345678") == 0x2D3FB5F16994C330, "a whole block hashes to MurmurHash3's reference digest");
	assert(hashBytes(cast(const(ubyte)[]) "foo", 42) == 0xF4569D51637053F2, "seed 42 gives MurmurHash3's reference digest");
	assert(hashBytes(cast(const(ubyte)[]) "interned text", 0xDEADBEEF) == 0xA9E8FF826BCFE622, "seed 0xDEADBEEF gives MurmurHash3's reference digest");
	assert(hashBytes(cast(const(ubyte)[]) "The quick brown fox jumps over the lazy dog") == 0xE34BBC7BBC071B6C, "blocks with a tail hash to MurmurHash3's reference digest");
}
