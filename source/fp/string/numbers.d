/// Numbers as text: writing integers in decimal or hexadecimal into a stack buffer or onto a `String`, writing a `double` in the shortest form that reads back as itself, and parsing integers and floating-point numbers.
/// Integer formatting and parsing are independent of the C locale; `appendFloat` and `parseFloat` use C's `snprintf` and `strtod` and expect the `"C"` locale.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String text;
/// scope(exit) fp.string.free(text);
/// assert(appendSigned(text, -42));
/// assert(appendHex(text, 255, 4));
/// assert(fp.string.equal(text, "-4200ff"));
/// assert(parseSigned("-42").get.value == -42);
/// assert(parseUnsigned("ff", 16).get.value == 255);
/// ---
module fp.string.numbers;

static import core.stdc.stdio;
static import core.stdc.stdlib;
static import fp.pointer;
static import fp.string;
import fp.string : concatenate, free, size, slice;
import fp.string.ascii : isDigit, isHexDigit, isWhitespace, toLower;
static import std.typecons;
version(unittest) {
	static import fp.dynarray;
	static import fp.testing;
}


@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// The most characters `formatUnsigned` or `formatSigned` writes: twenty digits and a sign.
///
/// Examples:
/// ---
/// char[maxDecimalSize] buffer;
/// assert(formatSigned(long.min, buffer).length == maxDecimalSize - 1);
/// ---
enum size_t maxDecimalSize = 21;

/// The most digits `formatHex` writes: sixteen, one for each four bits of a `ulong`.
///
/// Examples:
/// ---
/// char[maxHexSize] buffer;
/// assert(formatHex(ulong.max, buffer).length == maxHexSize);
/// ---
enum size_t maxHexSize = ulong.sizeof * 2;

/// A parsed unsigned integer, as `parseUnsigned` returns it.
struct Unsigned {
	ulong value; /// The number.
}

/// A parsed signed integer, as `parseSigned` returns it.
struct Signed {
	long value; /// The number.
}

/// A parsed floating-point number, as `parseFloat` returns it.
struct Float {
	double value; /// The number.
}


// --- formatting into a buffer ------------------------------------------------

/// `value` written in decimal into the end of `buffer`, returned as the slice holding it.
/// It cannot fail.
///
/// Params:
///   value = Unsigned 64-bit integer to format.
///   buffer = Fixed-size caller buffer receiving the decimal digits at its tail.
///
/// Returns: Slice within `buffer` containing the formatted decimal digits.
///
/// Examples:
/// ---
/// char[maxDecimalSize] buffer;
/// assert(formatUnsigned(0, buffer) == "0");
/// assert(formatUnsigned(ulong.max, buffer) == "18446744073709551615");
/// ---
const(char)[] formatUnsigned(ulong value, return ref char[maxDecimalSize] buffer) {
	size_t at = buffer.length;
	do {
		assert(at > 0, "a ulong has at most twenty digits, which fit");
		--at;
		buffer[at] = cast(char)('0' + value % 10);
		value /= 10;
	} while (value != 0);

	assert(at < buffer.length, "at least one digit is written");
	assert(buffer[at] != '0' || at + 1 == buffer.length, "no leading zero except single zero");
	return buffer[at .. $];
}

/// `value` written in decimal, with a leading `-` when negative, into the end of `buffer`.
/// It cannot fail.
///
/// Params:
///   value = Signed 64-bit integer to format.
///   buffer = Fixed-size caller buffer receiving the formatted digits at its tail.
///
/// Returns: Slice within `buffer` containing the formatted signed decimal text.
///
/// Examples:
/// ---
/// char[maxDecimalSize] buffer;
/// assert(formatSigned(-7, buffer) == "-7");
/// assert(formatSigned(long.min, buffer) == "-9223372036854775808");
/// ---
const(char)[] formatSigned(long value, return ref char[maxDecimalSize] buffer) {
	// Negated as unsigned, so `long.min`, whose magnitude no `long` holds, works too.
	immutable magnitude = value < 0 ? 0UL - cast(ulong) value : cast(ulong) value;
	immutable digitsSize = formatUnsigned(magnitude, buffer).size;
	if (value >= 0) return buffer[$ - digitsSize .. $];
	buffer[$ - digitsSize - 1] = '-';

	assert(digitsSize < buffer.length, "a magnitude leaves room for its sign");
	assert(buffer[$ - digitsSize].isDigit, "the sign is followed by the digits");
	return buffer[$ - digitsSize - 1 .. $];
}

/// `value` written in lowercase hexadecimal, padded with zeros to at least `width` digits (at most `maxHexSize`), into the end of `buffer`.
/// It cannot fail.
///
/// Params:
///   value = Unsigned 64-bit integer to format.
///   buffer = Fixed-size caller buffer receiving the hex digits at its tail.
///   width = Minimum digit width padded with leading zeros (at most `maxHexSize`).
///
/// Returns: Slice within `buffer` containing the lowercase hexadecimal digits.
///
/// Examples:
/// ---
/// char[maxHexSize] buffer;
/// assert(formatHex(0xAB, buffer) == "ab");
/// assert(formatHex(0xAB, buffer, 4) == "00ab");
/// assert(formatHex(0, buffer) == "0");
/// ---
const(char)[] formatHex(ulong value, return ref char[maxHexSize] buffer, size_t width = 0) {
	assert(width <= maxHexSize, "the width fits the buffer");

	static immutable char[16] digitsOf = "0123456789abcdef";
	size_t at = buffer.length;
	do {
		assert(at > 0, "a ulong has at most sixteen hex digits, which fit");
		--at;
		buffer[at] = digitsOf[value & 0xF];
		value >>= 4;
	} while (value != 0);
	while (buffer.length - at < width) {
		--at;
		buffer[at] = '0';
	}

	assert(buffer.length - at >= width, "the digits are padded to width");
	assert(buffer.length - at >= 1, "at least one digit is written");
	return buffer[at .. $];
}


// --- appending to a String ---------------------------------------------------

/// Appends `value` in decimal to `text`.
/// Returns false if `text` could not grow, leaving it unchanged.
///
/// Params:
///   text = Destination `String` to append decimal digits to.
///   value = Unsigned 64-bit integer to append.
///
/// Returns: True on success, or false if `text` could not grow.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String text;
/// scope(exit) fp.string.free(text);
/// assert(appendUnsigned(text, 0));
/// assert(appendUnsigned(text, 18446744073709551615UL));
/// assert(fp.string.equal(text, "018446744073709551615"));
/// ---
bool appendUnsigned(ref fp.string.String text, ulong value) {
	char[maxDecimalSize] buffer;
	const(char)[] digits = formatUnsigned(value, buffer);
	assert(digits.size > 0, "at least one digit is written");
	assert(digits.size < maxDecimalSize, "an unsigned number leaves the sign's slot unused");

	return text.concatenate(digits);
}

/// Appends `value` in decimal, with a leading `-` when negative, to `text`.
/// Returns false if `text` could not grow, leaving it unchanged.
///
/// Params:
///   text = Destination `String` to append signed decimal text to.
///   value = Signed 64-bit integer to append.
///
/// Returns: True on success, or false if `text` could not grow.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String text;
/// scope(exit) fp.string.free(text);
/// assert(text.appendSigned(-9223372036854775807L - 1));
/// assert(text.appendSigned(7));
/// assert(fp.string.equal(text, "-92233720368547758087"));
/// ---
bool appendSigned(ref fp.string.String text, long value) {
	char[maxDecimalSize] buffer;
	const(char)[] digits = formatSigned(value, buffer);
	assert(digits.size > 0, "at least one digit is written");
	assert((digits[0] == '-') == (value < 0), "only a negative number gets a sign");

	return text.concatenate(digits);
}

/// Appends `value` in lowercase hexadecimal to `text`, padded with zeros to at least `width` digits (at most `maxHexSize`).
/// Returns false if `text` could not grow, leaving it unchanged.
///
/// Params:
///   text = Destination `String` to append hexadecimal digits to.
///   value = Unsigned 64-bit integer to append.
///   width = Minimum digit width padded with leading zeros (at most `maxHexSize`).
///
/// Returns: True on success, or false if `text` could not grow.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String text;
/// scope(exit) fp.string.free(text);
/// assert(text.appendHex(0xAB, 4));
/// assert(text.appendHex(0));
/// assert(fp.string.equal(text, "00ab0"));
/// ---
bool appendHex(ref fp.string.String text, ulong value, size_t width = 0) {
	assert(width <= maxHexSize, "the width fits the buffer");

	char[maxHexSize] buffer;
	const(char)[] digits = formatHex(value, buffer, width);
	assert(digits.size >= width, "the digits are padded to width");

	return text.concatenate(digits);
}

/// Appends `value` to `text` in the shortest decimal form that reads back as the same `double`: `0.1`, `1e+300`, `inf`, `-inf` or `nan`.
/// Returns false if `text` could not grow, or if C's `snprintf` failed, which it does not for a `double` in the `"C"` locale; either way `text` is unchanged.
///
/// Params:
///   text = Destination `String` to append the formatted float to.
///   value = Floating-point number to format.
///
/// Returns: True on success, or false if `text` could not grow or formatting failed.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String text;
/// scope(exit) fp.string.free(text);
/// assert(text.appendFloat(0.1));
/// assert(text.appendFloat(1e300));
/// assert(text.appendFloat(-double.infinity));
/// assert(fp.string.equal(text, "0.11e+300-inf"));
/// ---
bool appendFloat(ref fp.string.String text, double value) @trusted {
	char[floatTextCapacity] buffer;
	int written = 0;
	foreach (precision; 1 .. roundTripDigits + 1) {
		written = core.stdc.stdio.snprintf(buffer.ptr, buffer.length, "%.*g", precision, value);
		if (written <= 0 || written >= buffer.length) return false;
		if (value != value || core.stdc.stdlib.strtod(buffer.ptr, null) == value) break;
	}

	assert(written > 0, "snprintf wrote the number");
	assert(written < buffer.length, "the number fits the buffer");
	assert(value != value || core.stdc.stdlib.strtod(buffer.ptr, null) == value, "the written number reads back as itself");
	return text.concatenate(buffer[0 .. written]);
}


// --- parsing -----------------------------------------------------------------

/// The value of ASCII hexadecimal digit `digit` (0 to 15).
///
/// Params:
///   digit = ASCII hexadecimal digit, in either case.
///
/// Returns: Numeric value 0..15 of `digit`.
///
/// Examples:
/// ---
/// assert('7'.hexDigitValue == 7);
/// assert('b'.hexDigitValue == 11);
/// assert('F'.hexDigitValue == 15);
/// ---
uint hexDigitValue(char digit) {
	assert(digit.isHexDigit, "only a hexadecimal digit has a value");

	if (digit.isDigit) return digit - '0';
	immutable lowered = digit.toLower;

	assert(lowered >= 'a', "a hex digit that is no decimal digit is a letter from a");
	assert(lowered <= 'f', "a hex digit that is no decimal digit is a letter up to f");
	return lowered - 'a' + 10;
}

/// Reads all of `digits` in `base` (2 to 16, 10 by default) as an unsigned number.
/// Returns null if `digits` is empty, holds an invalid character, or overflows `ulong`.
///
/// Params:
///   digits = Non-empty digit sequence to parse.
///   base = Radix between 2 and 16 (default 10).
///
/// Returns: Parsed `Unsigned`, or an empty `Nullable` on invalid syntax or overflow.
///
/// Examples:
/// ---
/// assert("ff".parseUnsigned(16).get.value == 255);
/// assert("18446744073709551615".parseUnsigned.get.value == ulong.max);
/// assert("18446744073709551616".parseUnsigned.isNull);
/// assert("12".parseUnsigned(2).isNull);
/// assert("".parseUnsigned.isNull);
/// ---
std.typecons.Nullable!Unsigned parseUnsigned(const(char)[] digits, uint base = 10) {
	assert(base >= 2, "a base is at least 2");
	assert(base <= 16, "a base is at most 16, the last with digits from 0-9a-f");

	if (digits.size == 0) return typeof(return).init;
	ulong value = 0;
	foreach (character; digits) {
		if (!character.isHexDigit) return typeof(return).init;
		immutable digit = character.hexDigitValue;
		if (digit >= base) return typeof(return).init;
		if (value > (ulong.max - digit) / base) return typeof(return).init;
		value = value * base + digit;
	}

	assert(digits.size > 1 || value < base, "one digit is below the base");
	return typeof(return)(Unsigned(value));
}

/// Reads all of `text` as a signed number: an optional `+` or `-`, then digits of `base`.
/// Returns null if `text` is not entirely such a number or overflows `long`.
///
/// Params:
///   text = Optional sign followed by digits in `base`.
///   base = Radix between 2 and 16 (default 10).
///
/// Returns: Parsed `Signed`, or an empty `Nullable` on invalid syntax or overflow.
///
/// Examples:
/// ---
/// assert("-42".parseSigned.get.value == -42);
/// assert("+7".parseSigned.get.value == 7);
/// assert("-ff".parseSigned(16).get.value == -255);
/// assert("-9223372036854775808".parseSigned.get.value == long.min);
/// assert("9223372036854775808".parseSigned.isNull);
/// assert("-".parseSigned.isNull);
/// assert("--1".parseSigned.isNull);
/// ---
std.typecons.Nullable!Signed parseSigned(const(char)[] text, uint base = 10) {
	immutable negative = text.size != 0 && text[0] == '-';
	immutable hasSign = text.size != 0 && (text[0] == '-' || text[0] == '+');
	const digits = hasSign ? text[1 .. $] : text;

	immutable magnitude = digits.parseUnsigned(base);
	if (magnitude.isNull) return typeof(return).init;

	immutable limit = negative ? 0UL - cast(ulong) long.min : cast(ulong) long.max;
	if (magnitude.get.value > limit) return typeof(return).init;

	immutable value = negative ? cast(long)(0UL - magnitude.get.value) : cast(long) magnitude.get.value;

	assert(negative ? value <= 0 : value >= 0, "the sign decides which side of 0 the value is on");
	return typeof(return)(Signed(value));
}

/// Reads all of `text` as a decimal or hexadecimal floating-point number via C's `strtod` in the `"C"` locale.
/// Returns null if `text` is not entirely a number or a copy of a long `text` could not be allocated.
///
/// Params:
///   text = Decimal or hexadecimal floating-point text to parse.
///
/// Returns: Parsed `Float`, or an empty `Nullable` on invalid syntax or allocation refusal.
///
/// Examples:
/// ---
/// assert("1.5e3".parseFloat.get.value == 1500);
/// assert("1e999".parseFloat.get.value == double.infinity);
/// assert("1x".parseFloat.isNull);
/// assert("".parseFloat.isNull);
/// ---
std.typecons.Nullable!Float parseFloat(const(char)[] text) @trusted {
	// strtod skips leading white space, which is not part of a number.
	if (text.size == 0 || text[0].isWhitespace) return typeof(return).init;

	char[floatTextCapacity] small;
	fp.string.String copy;
	scope(exit) copy.free();
	char* terminated = fp.string.terminatedCopy(text, small[], copy);
	if (terminated is null) return typeof(return).init;

	char* end;
	immutable value = core.stdc.stdlib.strtod(terminated, &end);
	assert(end >= terminated, "strtod stops no earlier than where it starts");
	assert(end <= terminated + text.size, "strtod stops no later than the terminator");
	if (end != terminated + text.size) return typeof(return).init;

	return typeof(return)(Float(value));
}


// --- helpers -----------------------------------------------------------------

// Significant digits that make every `double` read back as itself; fewer usually do, and read better.
private enum int roundTripDigits = 17;

// Room for any `double` written with `roundTripDigits` digits (sign, point, exponent and terminator included), and the stack copy `parseFloat` makes of shorter texts.
private enum size_t floatTextCapacity = 32;


// --- tests -------------------------------------------------------------------

@system unittest {
	char[maxDecimalSize] decimal;
	assert(formatUnsigned(10, decimal) == "10", "a trailing zero is kept");
	assert(formatSigned(0, decimal) == "0", "zero has no sign");
	assert(formatSigned(long.max, decimal) == "9223372036854775807", "the largest long is written in full");
	char[maxHexSize] hex;
	assert(formatHex(ulong.max, hex) == "ffffffffffffffff", "the largest ulong fills the hex buffer");
	assert(formatHex(1, hex, maxHexSize) == "0000000000000001", "padding fills to the width");
	assert(formatHex(0xDEADBEEF, hex, 2) == "deadbeef", "a width below the digit count changes nothing");
}

@system unittest {
	fp.string.String text;
	scope(exit) text.free();
	assert(text.appendSigned(0), "appending a number succeeds");
	assert(text.appendSigned(-5), "appending a number succeeds");
	assert(text.appendHex(0xDEADBEEF), "appending a number succeeds");
	assert(text.appendHex(1, 16), "appending a number succeeds");
	assert(text.slice == "0-5deadbeef0000000000000001", "the numbers are appended in order");

	static immutable double[7] samples = [1.0 / 3, 2.0 / 3, 123_456_789.123_456_789, double.min_normal, double.max, -0.0, 0.300_000_000_000_000_04];
	foreach (value; samples) {
		fp.string.String written;
		scope(exit) written.free();
		assert(written.appendFloat(value), "appending a double succeeds");
		assert(written.slice.parseFloat.get.value == value, "a written double reads back as itself");
	}

	auto full = fp.string.clone("x").get;
	scope(exit) full.free();
	// A clone has no spare capacity, so each append below has to grow it.
	assert(full.size == fp.dynarray.capacity(fp.dynarray.DynamicArray!char(full.ptr)), "a clone has no spare capacity");
	immutable before = full.size;
	const rationed = fp.testing.limitAllocations(0);
	assert(!full.appendUnsigned(1), "appending is refused with no allocation allowed");
	assert(!full.appendSigned(-1), "appending is refused with no allocation allowed");
	assert(!full.appendHex(1), "appending is refused with no allocation allowed");
	assert(!full.appendFloat(1.5), "appending is refused with no allocation allowed");
	fp.testing.restoreAllocator(rationed);
	assert(full.size == before, "refused appends leave the size alone");
	assert(full.ptr[before] == '\0', "refused appends leave the terminator alone");
}

@system unittest {
	foreach (character; "0123456789abcdefABCDEF") {
		immutable expected = character.isDigit ? character - '0' : character.toLower - 'a' + 10;
		assert(character.hexDigitValue == expected, "each hex digit has its value");
	}

	assert("777".parseUnsigned(8).get.value == 511, "octal digits parse in base 8");
	assert("101".parseUnsigned(2).get.value == 5, "binary digits parse in base 2");
	assert("FFFFFFFFFFFFFFFF".parseUnsigned(16).get.value == ulong.max, "the largest ulong parses in hex");
	assert("10000000000000000".parseUnsigned(16).isNull, "one past the largest ulong overflows");
	assert("8".parseUnsigned(8).isNull, "a digit at the base is invalid");
	assert("1_0".parseUnsigned.isNull, "a separator is invalid");
	assert("-1".parseUnsigned.isNull, "an unsigned number has no sign");
	assert("+1".parseUnsigned.isNull, "an unsigned number has no plus sign either");

	assert("0".parseSigned.get.value == 0, "zero parses");
	assert("-0".parseSigned.get.value == 0, "negative zero parses as zero");
	assert("9223372036854775807".parseSigned.get.value == long.max, "the largest long parses");
	assert("-9223372036854775809".parseSigned.isNull, "one below the smallest long overflows");
	assert("+".parseSigned.isNull, "a sign alone is no number");
	assert("".parseSigned.isNull, "the empty text is no number");
	assert(" 1".parseSigned.isNull, "leading whitespace is invalid");
	assert("1-".parseSigned.isNull, "a trailing sign is invalid");
	assert("-777".parseSigned(8).get.value == -511, "a signed octal number parses");

	assert("0x1p-2".parseFloat.get.value == 0.25, "a hexadecimal float parses");
	assert("-0".parseFloat.get.value == 0, "negative zero parses");
	assert("inf".parseFloat.get.value == double.infinity, "infinity parses");
	assert("-1e400".parseFloat.get.value == -double.infinity, "an overflowing exponent parses as infinity");
	assert(" 1".parseFloat.isNull, "leading whitespace is invalid");
	assert("1 ".parseFloat.isNull, "trailing whitespace is invalid");
	assert("\t1".parseFloat.isNull, "a leading tab is invalid");
	assert("1e-400".parseFloat.get.value == 0, "an underflowing exponent parses as zero");
	char[100] longDigits = '1';
	assert(longDigits[].parseFloat.get.value > 1e98, "a text longer than the stack copy parses through a heap copy");
	const rationed = fp.testing.limitAllocations(0);
	assert(longDigits[].parseFloat.isNull, "a long text is refused when its copy is refused");
	fp.testing.restoreAllocator(rationed);
}
