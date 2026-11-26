/// UTF-8 and UTF-16: encoding and decoding codepoints, validating and counting UTF-8 text, converting it to and from UTF-16 code units or codepoint arrays, and looking codepoints up in Unicode property tables.
///
/// Decoding is safe on arbitrary bytes: an ill-formed sequence decodes as its lead byte with `valid == false` and consumes one byte, so a scan that ignores validity still advances.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String text;
/// scope(exit) fp.string.free(text);
/// assert(append(text, 0x20AC) == EncodeError.none);
/// size_t at = 0;
/// auto decoded = decode(fp.string.slice(text), at);
/// assert(decoded.valid);
/// assert(decoded.codepoint == 0x20AC);
/// assert(at == 3);
/// assert(firstInvalid(text) == fp.pointer.notFound);
/// assert(utf16Size(text) == 1);
/// ---
module fp.string.utf;

static import fp.algorithms;
static import fp.dynarray;
import fp.dynarray : capacity, free, pushBack, reserve, size, slice;
static import fp.pointer;
static import fp.string;
import fp.string : concatenate, free, size, slice;
static import std.typecons;
version(unittest) static import fp.testing;


@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// The most bytes one codepoint takes in UTF-8.
///
/// Examples:
/// ---
/// char[maxSequenceSize] buffer;
/// assert(encode(maxCodepoint, buffer).size == maxSequenceSize);
/// ---
enum size_t maxSequenceSize = 4;

/// The largest Unicode codepoint.
///
/// Examples:
/// ---
/// char[maxSequenceSize] buffer;
/// assert(encode(maxCodepoint + 1, buffer).error == EncodeError.outOfRange);
/// ---
enum uint maxCodepoint = 0x10FFFF;

/// The first and last UTF-16 surrogate codepoints, which UTF-8 never encodes.
///
/// Examples:
/// ---
/// char[maxSequenceSize] buffer;
/// assert(encode(surrogateFirst, buffer).error == EncodeError.surrogate);
/// assert(encode(surrogateLast + 1, buffer).error == EncodeError.none);
/// ---
enum uint surrogateFirst = 0xD800;

/// Ditto
enum uint surrogateLast = 0xDFFF;

/// U+FFFD, the codepoint written in place of one that cannot be encoded.
///
/// Examples:
/// ---
/// char[maxSequenceSize] buffer;
/// assert(encode(replacementCharacter, buffer).size == 3);
/// ---
enum uint replacementCharacter = 0xFFFD;

/// Why a codepoint could not be encoded as UTF-8, or appended once encoded.
enum EncodeError : ubyte {
	none, /// It was encoded (and appended).
	outOfRange, /// Above U+10FFFF.
	surrogate, /// U+D800-U+DFFF: UTF-16 machinery, never valid in UTF-8.
	allocationRefused, /// Encodable, but the string could not grow to hold it.
}

/// The result of `encode`: bytes written (0 on error) and why it failed, if it did.
struct Encoded {
	size_t size; /// Bytes written to the output buffer (0 on error).
	EncodeError error; /// `EncodeError.none` on success.
}

/// The result of `decode`: the decoded codepoint (or raw lead byte when ill-formed) and whether the sequence was valid UTF-8.
struct Decoded {
	uint codepoint; /// Decoded scalar value, or raw lead byte when `!valid`.
	bool valid; /// Whether the bytes formed valid UTF-8.
}


// --- encoding ----------------------------------------------------------------

/// Encodes `codepoint` into the start of `out_`.
/// Returns an `Encoded` holding the byte count written (0 on error) and `error`.
///
/// Params:
///   codepoint = Unicode scalar value to encode as UTF-8.
///   out_ = Output buffer.
///
/// Returns: `Encoded` containing the byte count written (0 on error) and `EncodeError`.
///
/// Examples:
/// ---
/// char[4] buffer;
/// auto ok = encode(0x20AC, buffer);
/// assert(ok.size == 3);
/// assert(ok.error == EncodeError.none);
/// assert(buffer[0 .. 3] == "€");
/// auto bad = encode(0xD800, buffer);
/// assert(bad.size == 0);
/// assert(bad.error == EncodeError.surrogate);
/// ---
Encoded encode(uint codepoint, ref char[maxSequenceSize] out_) {
	if (codepoint > maxCodepoint) return Encoded(0, EncodeError.outOfRange);
	if (codepoint >= surrogateFirst && codepoint <= surrogateLast) return Encoded(0, EncodeError.surrogate);

	size_t written;
	if (codepoint <= 0x7F) {
		out_[0] = cast(char) codepoint;
		written = 1;
	} else if (codepoint <= 0x7FF) {
		out_[0] = cast(char)(0xC0 | (codepoint >> 6));
		out_[1] = cast(char)(continuationTag | (codepoint & payloadMask));
		written = 2;
	} else if (codepoint <= 0xFFFF) {
		out_[0] = cast(char)(0xE0 | (codepoint >> 12));
		out_[1] = cast(char)(continuationTag | ((codepoint >> 6) & payloadMask));
		out_[2] = cast(char)(continuationTag | (codepoint & payloadMask));
		written = 3;
	} else {
		out_[0] = cast(char)(0xF0 | (codepoint >> 18));
		out_[1] = cast(char)(continuationTag | ((codepoint >> 12) & payloadMask));
		out_[2] = cast(char)(continuationTag | ((codepoint >> 6) & payloadMask));
		out_[3] = cast(char)(continuationTag | (codepoint & payloadMask));
		written = maxSequenceSize;
	}

	assert(sequenceSize(out_[0]) == written, "the lead byte announces as many bytes as were written");
	return Encoded(written, EncodeError.none);
}

/// Encodes `codepoint` as UTF-8 and appends it to `text`.
/// Returns `EncodeError.none`, or why nothing was appended.
///
/// Params:
///   text = Destination `String` to append UTF-8 bytes to.
///   codepoint = Unicode scalar value to encode and append.
///
/// Returns: `EncodeError.none` on success, or the reason nothing was appended.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String text;
/// scope(exit) fp.string.free(text);
/// assert(append(text, 0xE9) == EncodeError.none);
/// assert(fp.string.equal(text, "é"));
/// assert(append(text, 0x110000) == EncodeError.outOfRange);
/// ---
EncodeError append(ref fp.string.String text, uint codepoint) {
	immutable before = fp.string.size(text);
	char[maxSequenceSize] buffer;
	immutable encoded = encode(codepoint, buffer);
	if (encoded.error != EncodeError.none) return encoded.error;

	if (!fp.string.concatenate(text, buffer[0 .. encoded.size]))
		return EncodeError.allocationRefused;

	assert(fp.string.size(text) == before + encoded.size, "the encoded bytes were appended");
	return EncodeError.none;
}


// --- decoding and inspection -------------------------------------------------

/// Decodes the codepoint starting at `text[at]`, advancing `at` past it.
/// Safe on arbitrary bytes: an ill-formed sequence returns `valid == false`, decodes as its lead byte, and consumes one byte.
///
/// Params:
///   text = UTF-8 byte slice to decode from.
///   at = Byte offset of the sequence to decode, advanced past it.
///
/// Returns: `Decoded` holding the codepoint and validity flag.
///
/// Examples:
/// ---
/// size_t at = 0;
/// auto euro = decode("€x", at);
/// assert(euro.valid);
/// assert(euro.codepoint == 0x20AC);
/// assert(at == 3);
/// auto next = decode("€x", at);
/// assert(next.valid);
/// assert(next.codepoint == 'x');
/// assert(at == 4);
///
/// size_t other = 0;
/// auto bad = decode("\xE2", other);
/// assert(!bad.valid);
/// assert(bad.codepoint == 0xE2);
/// assert(other == 1);
/// ---
Decoded decode(const(char)[] text, ref size_t at) {
	assert(at < text.size, "there must be a byte to decode");

	immutable start = at;
	immutable lead = cast(ubyte) text[at];
	if (lead < 0x80) {
		++at;
		return Decoded(lead, true);
	}

	// `least` is the smallest codepoint needing `length` bytes; anything below it is an overlong encoding.
	size_t length = 0;
	uint codepoint = 0;
	uint least = 0;
	if ((lead >> 5) == 0x6) {
		length = 2;
		codepoint = lead & 0x1F;
		least = 0x80;
	} else if ((lead >> 4) == 0xE) {
		length = 3;
		codepoint = lead & 0x0F;
		least = 0x800;
	} else if ((lead >> 3) == 0x1E) {
		length = maxSequenceSize;
		codepoint = lead & 0x07;
		least = 0x10000;
	}

	bool valid = length != 0 && length <= text.size - at;
	immutable checkEnd = valid ? length : 1;
	foreach (index; 1 .. checkEnd) {
		immutable continuation = cast(ubyte) text[at + index];
		if (!isContinuation(cast(char) continuation)) {
			valid = false;
			break;
		}
		codepoint = (codepoint << 6) | (continuation & payloadMask);
	}
	immutable overlong = codepoint < least;
	immutable surrogate = codepoint >= surrogateFirst && codepoint <= surrogateLast;
	if (overlong || codepoint > maxCodepoint || surrogate) valid = false;

	if (!valid) {
		++at;
		return Decoded(lead, false);
	}

	at += length;

	assert(at > start, "decoding always advances");
	assert(at <= text.size, "offset is within text bounds");
	assert(at - start <= maxSequenceSize, "a sequence is at most four bytes");
	assert(codepoint >= least, "a valid sequence is not overlong");
	assert(codepoint <= maxCodepoint, "a valid sequence is within Unicode");
	return Decoded(codepoint, true);
}

/// The size in bytes of the UTF-8 sequence lead byte `lead` starts: 1 for ASCII, continuation bytes, or invalid leads, so stepping by it always advances.
///
/// Params:
///   lead = First byte of a UTF-8 sequence.
///
/// Returns: Expected UTF-8 sequence length in bytes (1..4).
///
/// Examples:
/// ---
/// assert(sequenceSize('a') == 1);
/// assert(sequenceSize("é"[0]) == 2);
/// assert(sequenceSize("€"[0]) == 3);
/// assert(sequenceSize("😀"[0]) == 4);
/// assert(sequenceSize("é"[1]) == 1);
/// ---
size_t sequenceSize(char lead) {
	immutable leadByte = cast(ubyte) lead;
	if (leadByte >= 0xF8) return 1;
	if (leadByte >= 0xF0) return maxSequenceSize;
	if (leadByte >= 0xE0) return 3;
	if (leadByte >= 0xC0) return 2;
	return 1;
}

/// Whether byte `unit` continues a UTF-8 sequence (`10xxxxxx`) rather than starting one.
///
/// Params:
///   unit = One byte of UTF-8 text.
///
/// Returns: True for a continuation byte.
///
/// Examples:
/// ---
/// assert(isContinuation("é"[1]));
/// assert(!isContinuation("é"[0]));
/// assert(!isContinuation('a'));
/// ---
bool isContinuation(char unit) {
	return (unit & continuationMask) == continuationTag;
}

/// The index of the first byte of `text` that does not start a well-formed UTF-8 sequence, or `fp.pointer.notFound` if `text` is valid UTF-8.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to validate as UTF-8.
///
/// Returns: Index of the first ill-formed byte, or `fp.pointer.notFound` if valid.
///
/// Examples:
/// ---
/// static import fp.pointer;
/// assert(firstInvalid("héllo") == fp.pointer.notFound);
/// assert(firstInvalid(null) == fp.pointer.notFound);
/// assert(firstInvalid("ab\xFFc") == 2);
/// assert(firstInvalid("\xE2\x82") == 0);
/// ---
size_t firstInvalid(S)(S text) if (fp.string.isStringLike!S) {
	const(char)[] view = fp.string.slice(text);
	size_t at = 0;
	while (at < view.size) {
		immutable start = at;
		immutable decoded = decode(view, at);
		if (!decoded.valid) return start;
		assert(at > start, "decoding always advances");
	}

	assert(at == view.size, "the scan ends exactly at the end");
	return fp.pointer.notFound;
}

/// The number of codepoints in `text`, counting each ill-formed byte as one.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to count codepoints in.
///
/// Returns: Number of codepoints in `text` (counting each ill-formed byte as one).
///
/// Examples:
/// ---
/// assert(codepointCount("aé😀") == 3);
/// assert(codepointCount("\xFF\xFF") == 2);
/// assert(codepointCount(null) == 0);
/// ---
size_t codepointCount(S)(S text) if (fp.string.isStringLike!S) {
	const(char)[] view = fp.string.slice(text);
	size_t count = 0;
	size_t at = 0;
	while (at < view.size) {
		cast(void) decode(view, at);
		++count;
	}

	assert(count <= view.size, "a codepoint takes at least one byte");
	assert(cast(ulong) count * maxSequenceSize >= view.size, "a codepoint takes at most four bytes");
	return count;
}

/// The UTF-16 code units byte `unit` of UTF-8 text adds: 2 for a 4-byte lead, 0 for a continuation byte, and 1 otherwise.
///
/// Params:
///   unit = One byte of UTF-8 text.
///
/// Returns: Number of UTF-16 code units contributed by UTF-8 byte `unit` (0, 1, or 2).
///
/// Examples:
/// ---
/// assert(utf16Units('a') == 1);
/// assert(utf16Units("é"[0]) == 1);
/// assert(utf16Units("é"[1]) == 0);
/// assert(utf16Units("😀"[0]) == 2);
/// assert(utf16Units("😀"[3]) == 0);
/// ---
size_t utf16Units(char unit) {
	if (isContinuation(unit)) return 0;
	return sequenceSize(unit) == maxSequenceSize ? 2 : 1;
}

/// The number of UTF-16 code units well-formed UTF-8 `text` takes.
///
/// Params:
///   S = String-like type of `text`.
///   text = Well-formed UTF-8 string-like value.
///
/// Returns: Total UTF-16 code units needed to represent `text`.
///
/// Examples:
/// ---
/// assert(utf16Size("aé😀") == 4);
/// assert(utf16Size(null) == 0);
/// ---
size_t utf16Size(S)(S text) if (fp.string.isStringLike!S) {
	assert(firstInvalid(text) == fp.pointer.notFound, "text must be well-formed UTF-8");

	size_t units = 0;
	foreach (unit; fp.string.slice(text))
		units += utf16Units(unit);

	assert(units <= cast(ulong) fp.string.size(text) * 2, "UTF-16 never takes more units than UTF-8 takes bytes");
	return units;
}

/// Whether `codepoint` lies in one of the sorted, non-overlapping inclusive ranges of `table` (O(log n)).
///
/// Params:
///   table = Sorted, non-overlapping inclusive `[lo, hi]` codepoint ranges.
///   codepoint = Unicode codepoint to test.
///
/// Returns: True if `codepoint` falls within any range in `table`.
///
/// Examples:
/// ---
/// static immutable uint[2][3] letters = [[0x41, 0x5A], [0x61, 0x7A], [0xC0, 0xD6]];
/// assert(inRanges(letters[], 'q'));
/// assert(inRanges(letters[], 0xC5));
/// assert(!inRanges(letters[], '1'));
/// assert(!inRanges(letters[], 0xD7));
/// ---
bool inRanges(const(uint[2])[] table, uint codepoint) {
	immutable at = fp.algorithms.lowerBound!((range, value) => range[1] < value)(table, codepoint);

	assert(at == table.length || table[at][0] <= table[at][1], "each range in the table is ordered");
	assert(at == 0 || at == table.length || table[at - 1][1] < table[at][0], "the table's ranges are sorted and disjoint");
	return at < table.length && table[at][0] <= codepoint;
}


// --- conversion --------------------------------------------------------------

/// Decodes UTF-8 into a new `DynamicArray!uint` of codepoints; the dynarray is null when `text` is empty.
/// Returns a null `Nullable` if `text` is not valid UTF-8 or an allocation was refused.
///
/// Params:
///   S = String-like type of `text`.
///   text = UTF-8 string-like value to decode.
///
/// Returns: `DynamicArray!uint` of codepoints, or an empty `Nullable` on invalid UTF-8 or refusal.
///
/// Examples:
/// ---
/// static import fp.dynarray;
/// auto decoded = codepoints("hé").get;
/// scope(exit) fp.dynarray.free(decoded);
/// assert(fp.dynarray.size(decoded) == 2);
/// assert(decoded[1] == 0xE9);
/// assert(codepoints("\xFF").isNull);
/// assert(codepoints("").get.isNull);
/// ---
std.typecons.Nullable!(fp.dynarray.DynamicArray!uint) codepoints(S)(S text) @trusted if (fp.string.isStringLike!S) {
	const(char)[] view = text.slice;
	fp.dynarray.DynamicArray!uint out_;
	size_t at = 0;
	while (at < view.size) {
		immutable decoded = view.decode(at);
		if (!decoded.valid || !out_.pushBack(decoded.codepoint)) {
			out_.free();
			return typeof(return).init;
		}
	}

	assert(at == view.size, "the scan ends exactly at the end");
	assert(out_.size <= view.size, "a codepoint takes at least one byte");
	return typeof(return)(out_);
}

/// Converts UTF-8 into a new `DynamicArray!wchar` of UTF-16 code units, with a trailing 0 unit outside the size for Windows wide APIs.
/// Returns a null `Nullable` if `text` is not valid UTF-8 or an allocation was refused.
///
/// Params:
///   S = String-like type of `text`.
///   text = UTF-8 string-like value to convert.
///
/// Returns: `DynamicArray!wchar` of UTF-16 units, or an empty `Nullable` on invalid UTF-8 or refusal.
///
/// Examples:
/// ---
/// static import fp.dynarray;
/// auto units = "é😀".utf16.get;
/// scope(exit) fp.dynarray.free(units);
/// assert(fp.dynarray.size(units) == 3);
/// assert(units[0] == 0xE9);
/// assert(units[1] == 0xD83D);
/// assert(units[2] == 0xDE00);
/// assert(units.ptr[3] == 0);
/// assert("\xFF".utf16.isNull);
/// assert("".utf16.get.isNull);
/// ---
std.typecons.Nullable!(fp.dynarray.DynamicArray!wchar) utf16(S)(S text) @trusted if (fp.string.isStringLike!S) {
	const(char)[] view = text.slice;
	if (view.size == 0) return typeof(return)(fp.dynarray.DynamicArray!wchar.init);
	if (view.firstInvalid != fp.pointer.notFound) return typeof(return).init;

	// One extra slot holds the trailing NUL unit.
	fp.dynarray.DynamicArray!wchar out_;
	if (out_.reserve(view.utf16Size + 1) is null) return typeof(return).init;

	size_t at = 0;
	while (at < view.size) {
		immutable decoded = view.decode(at);
		bool pushed;
		if (decoded.codepoint < supplementaryFirst) {
			pushed = out_.pushBack(cast(wchar) decoded.codepoint);
		} else {
			immutable high = cast(wchar)(surrogateFirst + ((decoded.codepoint - supplementaryFirst) >> 10));
			immutable low = cast(wchar)(lowSurrogateFirst + (decoded.codepoint & surrogatePayloadMask));
			pushed = out_.pushBack(high) && out_.pushBack(low);
		}
		// `firstInvalid` found nothing invalid, and every unit has a slot reserved above, so neither can fail here.
		assert(decoded.valid, "the text was checked to be valid UTF-8");
		assert(pushed, "every unit had a slot reserved");
	}
	out_.ptr[out_.size] = 0;

	assert(out_.capacity > out_.size, "the trailing NUL unit has a slot");
	assert(out_.size == view.utf16Size, "the conversion made as many units as utf16Size counts");
	return typeof(return)(out_);
}

/// Encodes `codepoints` (a `uint` slice, `DynamicArray!uint`, or `uint*` fat pointer) as a new `String`.
/// Returns a null `Nullable` if any codepoint is unencodable or allocation was refused.
///
/// Params:
///   C = Type of `codepoints`: a `uint` slice, `DynamicArray!uint` or `uint*` fat pointer.
///   codepoints = Sequence of Unicode scalar values to encode.
///
/// Returns: Newly allocated UTF-8 `String`, or an empty `Nullable` on invalid codepoint or refusal.
///
/// Examples:
/// ---
/// static import fp.string;
/// uint[2] decoded = ['o', 0x4E16];
/// auto text = decoded[].fromCodepoints.get;
/// scope(exit) fp.string.free(text);
/// assert(fp.string.equal(text, "o世"));
/// ---
std.typecons.Nullable!(fp.string.String) fromCodepoints(C)(C codepoints) @trusted if (isSequenceOf!(uint, C)) {
	const(uint)[] view = viewOf!uint(codepoints);
	if (view.length == 0) return typeof(return)(fp.string.String.init);

	fp.dynarray.DynamicArray!char buffer;
	if (buffer.reserve(view.length) is null) return typeof(return).init;
	buffer.ptr[0] = '\0';
	auto out_ = fp.string.String(buffer.ptr);

	foreach (codepoint; view) {
		if (out_.append(codepoint) != EncodeError.none) {
			out_.free();
			return typeof(return).init;
		}
	}

	assert(out_.size >= view.length, "a codepoint takes at least one byte");
	assert(out_.size <= maxSequenceSize * view.length, "a codepoint takes at most four bytes");
	return typeof(return)(out_);
}

/// Converts UTF-16 code units (a `wchar` slice, `DynamicArray!wchar`, or `wchar*` fat pointer) into a new `String`.
/// Returns a null `Nullable` if invalid UTF-16 or allocation was refused.
///
/// Params:
///   U = Type of `units`: a `wchar` slice, `DynamicArray!wchar` or `wchar*` fat pointer.
///   units = Sequence of UTF-16 code units to decode.
///
/// Returns: Newly allocated UTF-8 `String`, or an empty `Nullable` on invalid UTF-16 or refusal.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto text = "é😀"w.fromUtf16.get;
/// scope(exit) fp.string.free(text);
/// assert(fp.string.equal(text, "é😀"));
/// wchar[1] lone = [0xD800];
/// assert(lone[].fromUtf16.isNull);
/// ---
std.typecons.Nullable!(fp.string.String) fromUtf16(U)(U units) @trusted if (isSequenceOf!(wchar, U)) {
	const(wchar)[] view = viewOf!wchar(units);
	if (view.length == 0) return typeof(return)(fp.string.String.init);

	fp.dynarray.DynamicArray!char buffer;
	if (buffer.reserve(view.length) is null) return typeof(return).init;
	buffer.ptr[0] = '\0';
	auto out_ = fp.string.String(buffer.ptr);

	size_t i = 0;
	while (i < view.length) {
		uint codepoint = view[i];
		++i;
		immutable isHighSurrogate = codepoint >= surrogateFirst && codepoint < lowSurrogateFirst;
		immutable lowFollows = i < view.length && view[i] >= lowSurrogateFirst && view[i] <= surrogateLast;
		if (isHighSurrogate && lowFollows) {
			codepoint = supplementaryFirst + ((codepoint - surrogateFirst) << 10) + (view[i] - lowSurrogateFirst);
			++i;
		}
		if (out_.append(codepoint) != EncodeError.none) {
			out_.free();
			return typeof(return).init;
		}
	}

	assert(out_.size >= view.length, "a unit takes at least one byte");
	assert(out_.size <= 3 * view.length, "a unit takes at most three bytes");
	return typeof(return)(out_);
}


// --- helpers -----------------------------------------------------------------

// A UTF-8 continuation byte is `10xxxxxx`: the mask picks the top two bits, the tag is their value, the payload mask the rest.
private enum ubyte continuationMask = 0xC0;
private enum ubyte continuationTag = 0x80;
private enum ubyte payloadMask = 0x3F;

// UTF-16 writes a codepoint from `supplementaryFirst` on as a surrogate pair.
// The low surrogate starts at `lowSurrogateFirst`, and each half carries ten bits.
private enum uint supplementaryFirst = 0x10000;
private enum uint lowSurrogateFirst = 0xDC00;
private enum uint surrogatePayloadMask = 0x3FF;

private enum bool isSequenceOf(E, S) = !__traits(isStaticArray, S) && (is(S : const(E)[]) || is(S : const(E)*) || is(immutable S == immutable fp.dynarray.DynamicArray!E));

private const(E)[] viewOf(E, S)(S sequence) @trusted {
	static if (is(immutable S == immutable fp.dynarray.DynamicArray!E)) {
		return sequence.slice;
	} else static if (is(S : const(E)[])) {
		return sequence;
	} else {
		return sequence[0 .. fp.pointer.size(sequence)];
	}
}


// --- tests -------------------------------------------------------------------

@system unittest {
	char[maxSequenceSize] buffer;
	assert(encode(0x110000, buffer) == Encoded(0, EncodeError.outOfRange), "a codepoint past U+10FFFF is out of range");
	assert(encode(0xDC00, buffer) == Encoded(0, EncodeError.surrogate), "a low surrogate is not encodable");
	assert(encode(0x1F600, buffer) == Encoded(4, EncodeError.none), "an emoji encodes in four bytes");
	assert(buffer == "\U0001F600", "the emoji's bytes are written");
	assert(encode(0x7FF, buffer).size == 2, "U+07FF is the last two-byte codepoint");
	assert(encode(0x800, buffer).size == 3, "U+0800 is the first three-byte codepoint");
	assert(encode(0xFFFF, buffer).size == 3, "U+FFFF is the last three-byte codepoint");
	assert(encode(0x10000, buffer).size == 4, "U+10000 is the first four-byte codepoint");

	fp.string.String out_;
	scope(exit) out_.free();
	assert(out_.append('A') == EncodeError.none, "appending ASCII succeeds");
	assert(out_.append(0x20AC) == EncodeError.none, "appending the euro sign succeeds");
	assert(out_.slice == "A\xe2\x82\xac", "both codepoints were appended as UTF-8");
	assert(out_.append(0x110000) == EncodeError.outOfRange, "appending past U+10FFFF is refused as out of range");
	assert(out_.append(0xD800) == EncodeError.surrogate, "appending a surrogate is refused");
	assert(out_.slice == "A\xe2\x82\xac", "refused appends leave the text alone");

	while (out_.size < fp.dynarray.DynamicArray!char(out_.ptr).capacity)
		assert(out_.append('x') == EncodeError.none, "appending within capacity succeeds");
	immutable filled = out_.size;
	const rationed = fp.testing.limitAllocations(0);
	assert(out_.append(0xE9) == EncodeError.allocationRefused, "appending past capacity reports the refusal");
	fp.testing.restoreAllocator(rationed);
	assert(out_.size == filled, "a refused append leaves the text alone");
}

@system unittest {
	static immutable string[4] whole = ["A", "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80"];
	static immutable uint[4] expected = [0x41, 0xE9, 0x20AC, 0x1F600];
	foreach (index, sequence; whole) {
		size_t at = 0;
		immutable decoded = sequence.decode(at);
		assert(decoded.valid, "a well-formed sequence decodes as valid");
		assert(decoded.codepoint == expected[index], "a well-formed sequence decodes to its codepoint");
		assert(at == sequence.size, "decoding consumes the whole sequence");
		assert(sequence[0].sequenceSize == sequence.size, "the lead byte announces the sequence's size");
		assert(sequence.utf16Size == (expected[index] >= 0x10000 ? 2 : 1), "supplementary codepoints take two UTF-16 units");
	}
	foreach (sequence; whole[1 .. $]) {
		auto truncated = sequence[0 .. $ - 1];
		size_t at = 0;
		immutable decoded = truncated.decode(at);
		assert(!decoded.valid, "a truncated sequence is invalid");
		assert(at == 1, "an invalid sequence consumes one byte");
		assert(decoded.codepoint == cast(ubyte) truncated[0], "an invalid sequence decodes as its lead byte");
		assert(truncated.firstInvalid == 0, "a truncated sequence is invalid from its first byte");
	}

	static immutable string[5] malformed = ["\xc3A", "\xc0\x80", "\xe0\x80\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80"];
	foreach (sequence; malformed) {
		size_t at = 0;
		immutable decoded = sequence.decode(at);
		assert(decoded.codepoint == cast(ubyte) sequence[0], "an invalid sequence decodes as its lead byte");
		assert(!decoded.valid, "bad continuations, overlong forms, surrogates and out-of-range codepoints are invalid");
		assert(at == 1, "an invalid sequence consumes one byte");
		assert(sequence.firstInvalid == 0, "a malformed sequence is invalid from its first byte");
		assert(sequence.codepoints.isNull, "decoding malformed text to codepoints fails");
	}
	size_t at = 0;
	assert("\xf4\x8f\xbf\xbf".decode(at) == Decoded(0x10FFFF, true), "U+10FFFF is the last valid codepoint");
	assert(at == 4, "U+10FFFF takes four bytes");
	assert('\x80'.sequenceSize == 1, "a continuation byte steps one byte");
	assert('\xFF'.sequenceSize == 1, "an invalid lead steps one byte");
	assert('\xF0'.utf16Units == 2, "a four-byte lead adds two UTF-16 units");
	assert('\xBF'.utf16Units == 0, "a continuation byte adds no UTF-16 units");
	assert("\xF0".utf16.isNull, "converting a lone lead byte to UTF-16 fails");
	assert("ok\xc3A".firstInvalid == 2, "firstInvalid finds the bad sequence after valid text");
	assert("ok\xc3A".codepointCount == 4, "an ill-formed byte counts as one codepoint");
	assert("héllo".firstInvalid == fp.pointer.notFound, "valid UTF-8 has no invalid byte");

	static immutable uint[2][1] single = [[5, 5]];
	assert(single[].inRanges(5), "a one-codepoint range holds its codepoint");
	assert(!single[].inRanges(4), "a codepoint below the range is outside it");
	assert(!single[].inRanges(6), "a codepoint above the range is outside it");
	assert(!(const(uint[2])[]).init.inRanges(0), "an empty table holds nothing");
	static immutable uint[2][3] several = [[1, 3], [10, 10], [20, 30]];
	foreach (codepoint; 0 .. 40) {
		immutable inside = (codepoint >= 1 && codepoint <= 3) || codepoint == 10 || (codepoint >= 20 && codepoint <= 30);
		assert(several[].inRanges(codepoint) == inside, "inRanges agrees with a linear check");
	}
}

@system unittest {
	auto decoded = "Hello, 世界 café \U0001F600".codepoints.get;
	scope(exit) decoded.free();
	uint[15] expected = ['H', 'e', 'l', 'l', 'o', ',', ' ', 0x4E16, 0x754C, ' ', 'c', 'a', 'f', 0xE9, ' '];
	assert(decoded.size == expected.length + 1, "every codepoint was decoded");
	foreach (i, codepoint; expected)
		assert(decoded[i] == codepoint, "each codepoint decodes in order");
	assert(decoded[expected.length] == 0x1F600, "the supplementary codepoint decodes last");

	auto utf8 = decoded.fromCodepoints.get;
	scope(exit) utf8.free();
	assert(utf8.slice == "Hello, 世界 café \U0001F600", "codepoints encode back to the original text");

	auto units = "Hello, 世界 café \U0001F600".utf16.get;
	scope(exit) units.free();
	assert(units[0 .. $] == "Hello, 世界 café \U0001F600"w, "the text converts to its UTF-16 units");
	assert(units.ptr[units.size] == 0, "a NUL unit follows the UTF-16 text");
	assert("\xe2\x82".utf16.isNull, "a truncated sequence does not convert to UTF-16");
	assert("a\xf0\x9f\x98".utf16.isNull, "a truncated supplementary sequence does not convert");
	assert("\xed\xa0\x80".utf16.isNull, "an encoded surrogate does not convert");

	auto roundTrip = units.fromUtf16.get;
	scope(exit) roundTrip.free();
	assert(roundTrip.slice == "Hello, 世界 café \U0001F600", "UTF-16 converts back to the original text");
	wchar[2] reversed = [0xDE00, 0xD83D];
	wchar[2] unpaired = ['a', 0xDC00];
	assert(reversed[].fromUtf16.isNull, "a surrogate pair in the wrong order is invalid");
	assert(unpaired[].fromUtf16.isNull, "a lone low surrogate is invalid");
	assert(!"a"w[0 .. 1].fromUtf16.isNull, "one ASCII unit converts");
	assert((wchar[]).init.fromUtf16.get.isNull, "no units convert to an empty string");
	assert((cast(wchar*) null).fromUtf16.get.isNull, "a null unit pointer converts to an empty string");

	assert("\xe2\x82".codepoints.isNull, "a truncated sequence does not decode");
	assert("\xf0\x9f\x98".codepoints.isNull, "a truncated supplementary sequence does not decode");
	ubyte[1] invalidByte = [0x80];
	assert((cast(char[]) invalidByte[]).codepoints.isNull, "a lone continuation byte does not decode");
	uint[1] outOfRange = [0x110000];
	assert(outOfRange[].fromCodepoints.isNull, "a codepoint past U+10FFFF does not encode");
	uint[1] surrogate = [0xD800];
	assert(surrogate[].fromCodepoints.isNull, "a surrogate codepoint does not encode");
	assert((uint[]).init.fromCodepoints.get.isNull, "no codepoints encode to an empty string");
	assert((cast(uint*) null).fromCodepoints.get.isNull, "a null codepoint pointer encodes to an empty string");

	auto previous = fp.testing.limitAllocations(1);
	assert("more than four codepoints".codepoints.isNull, "decoding past the first allocation is refused");
	fp.testing.restoreAllocator(previous);
	previous = fp.testing.limitAllocations(0);
	assert("x".utf16.isNull, "converting with no allocation allowed is refused");
	fp.testing.restoreAllocator(previous);
	previous = fp.testing.limitAllocations(1);
	assert("世界"w.fromUtf16.isNull, "converting past the first allocation is refused");
	fp.testing.restoreAllocator(previous);
	uint[2] wide = [0x4E16, 0x754C];
	previous = fp.testing.limitAllocations(1);
	assert(wide[].fromCodepoints.isNull, "encoding past the first allocation is refused");
	fp.testing.restoreAllocator(previous);
}
