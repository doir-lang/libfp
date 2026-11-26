/// Null-terminated dynamic strings on top of `fp.dynarray`.
/// A `String` is a one-word handle around a `char*` dynarray that always ends in a zero byte, so `text.ptr` passes straight to C.
/// A default-initialized `String` (`ptr is null`) is the empty string; release it explicitly with `scope(exit) free(text)`.
///
/// Every read-only string argument is `isStringLike`: a `String`, a C string (measured with `strlen`), a D slice or literal, or null.
/// Functions that construct a `String` return `Nullable!String` (null `Nullable` on refused allocation; empty `String.init` inside `Nullable` for an empty string).
/// Functions that mutate a `String` take it by `ref` and return `false` on refusal, leaving it unchanged.
/// Searches return an index or `fp.pointer.notFound`.
///
/// Character classes and case are in `fp.string.ascii`, and UTF-8 and UTF-16 in `fp.string.utf`.
///
/// Examples:
/// ---
/// auto text = clone("Hello").get;
/// scope(exit) text.free();
/// assert(text.concatenate(", World"));
/// assert(text.slice == "Hello, World");
/// assert(text.ptr[text.size] == '\0');
/// assert(text.find(',') == 5);
/// assert("  padded ".trim == "padded");
/// ---
module fp.string;

static import core.stdc.stdarg;
static import core.stdc.stdio;
static import core.stdc.string;
static import fp.algorithms;
static import fp.dynarray;
static import fp.pointer;
import ascii = fp.string.ascii;
import utf = fp.string.utf;
static import std.typecons;
version(unittest) static import fp.testing;


@nogc nothrow:


// --- public types ------------------------------------------------------------

/// A one-word handle to a null-terminated, growable UTF-8 string.
/// Release it explicitly with `scope(exit) free(s)`; `fp.lifecycle` hooks let containers manage it automatically.
///
/// Examples:
/// ---
/// String text;
/// scope(exit) text.free();
/// assert(text.isNull);
/// assert(text.size == 0);
/// assert(text.append("hi"));
/// assert(text[0] == 'h');
/// assert(text[0 .. $] == "hi");
/// ---
struct String {
	char* ptr = null; /// Null-terminated `fp.dynarray` storage, or null when nothing was ever allocated.

	@nogc nothrow:

	// wrapper: typed handle null predicate
	/// Whether the string has no allocation.
	/// A null `String` is empty, but so may be a non-null one, as after `replaceRange(s, 0, size(s), "")`; use `size` to test for emptiness.
	///
	/// Returns: True if `ptr` is null.
	@property bool isNull() const { return ptr is null; }

	/// Byte indexing, slicing, `$`, and `fp.lifecycle` hooks.
	/// `copyTo` frees what `destination` held first, and on refusal leaves it null; `destination` must not be this string or share its allocation.
	///
	/// Params:
	///   i = Byte index.
	///
	/// Returns: Byte at index `i`.
	///
	/// Examples:
	/// ---
	/// auto text = clone("hi").get;
	/// scope(exit) text.finalize();
	/// assert(text[0] == 'h');
	/// assert(text[0 .. $] == "hi");
	/// ---
	inout(char) opIndex(size_t i) inout @trusted {
		assert(i < .size(this), "index or range is within container bounds");

		return ptr[i];
	}

	/// Ditto
	inout(char)[] opSlice() inout @trusted { return .slice(this); }

	/// Ditto
	///
	/// Params:
	///   start = Start byte index.
	///   end = Exclusive end byte index.
	///
	/// Returns: Sub-slice of bytes.
	inout(char)[] opSlice(size_t start, size_t end) inout @trusted {
		assert(start <= end, "start offset does not exceed end offset");
		assert(end <= .size(this), "index or range is within container bounds");

		return ptr[start .. end];
	}

	/// Ditto
	size_t opDollar() const { return .size(this); }

	// wrapper: fp.lifecycle hook that names `free` for this handle
	/// Ditto
	void finalize() { .free(this); }

	/// Ditto
	///
	/// Params:
	///   destination = Destination string.
	void moveTo(ref String destination) {
		assert(destination.ptr is null || destination.ptr !is ptr, "cannot move container onto itself");

		destination.ptr = ptr;
		ptr = null;
	}

	/// Ditto
	///
	/// Params:
	///   destination = Destination string, freed first.
	///
	/// Returns: True on success, or false on refusal leaving `destination` null.
	bool copyTo(ref String destination) {
		assert(destination.ptr is null || destination.ptr !is ptr, "cannot copy container onto a handle to the same allocation");

		.free(destination);
		return cloneInto(destination, .slice(this));
	}

	/// Ditto
	///
	/// Params:
	///   first = First string.
	///   second = Second string.
	///
	/// Returns: True if `first` and `second` have identical bytes.
	static bool equal(ref const String first, ref const String second) {
		return .equal(first, second);
	}

	/// Ditto
	///
	/// Params:
	///   text = Target string.
	///
	/// Returns: Hash of the string bytes.
	static size_t contentHash(ref const String text) @trusted {
		const(char)[] view = .slice(text);
		return cast(size_t) fp.algorithms.hashBytes(cast(const(ubyte)[]) view);
	}
}

/// Whether `S` is accepted as a read-only string: a `String`, a `char*` of any qualifier, a D slice or literal, or `typeof(null)`.
/// Static arrays are excluded; pass `buffer[]` instead.
///
/// Params:
///   S = Type to test.
///
/// Examples:
/// ---
/// static assert(isStringLike!String);
/// static assert(isStringLike!(const String));
/// static assert(isStringLike!(char*));
/// static assert(isStringLike!string);
/// static assert(isStringLike!(typeof(null)));
/// static assert(!isStringLike!(char[4]));
/// static assert(!isStringLike!(int*));
/// static assert(!isStringLike!char);
/// ---
enum bool isStringLike(S) = !__traits(isStaticArray, S) && (is(immutable S == immutable String) || is(S : const(char)[]) || is(S : const(char)*));


// --- creation and freeing ----------------------------------------------------

/// A new `String` holding a copy of `text`, or an empty `String` if `text` is empty.
/// Returns a null `Nullable` if allocation was refused.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to copy.
///
/// Returns: New `String` copy (empty if `text` is empty), or an empty `Nullable` on refusal.
///
/// Examples:
/// ---
/// auto original = clone("text").get;
/// scope(exit) free(original);
/// auto copy = clone(original).get;
/// scope(exit) free(copy);
/// assert(copy.ptr !is original.ptr);
/// assert(equal(original, copy));
/// assert(clone("").get.isNull);
/// ---
std.typecons.Nullable!String clone(S)(S text) @trusted if (isStringLike!S) {
	const(char)[] view = slice(text);
	if (view.size == 0) return typeof(return)(String.init);

	fp.dynarray.DynamicArray!char array;
	if (fp.dynarray.growToSize(array, view.size) is null) return typeof(return).init;
	core.stdc.string.memcpy(array.ptr, view.ptr, view.size);
	array.ptr[view.size] = '\0';

	assert(validateInvariants(String(array.ptr)), "the copy is a well-formed string");
	assert(size(String(array.ptr)) == view.size, "the copy holds every byte of text");
	return typeof(return)(String(array.ptr));
}

/// Frees `text` and sets `text.ptr` to null; freeing an empty `String` is a no-op.
///
/// Params:
///   text = String to release (set to null).
///
/// Examples:
/// ---
/// auto text = clone("bye").get;
/// free(text);
/// assert(text.isNull);
/// ---
void free(ref String text) @trusted {
	free(cast(const String) text);
	text.ptr = null;
}

/// Ditto
///
/// Params:
///   text = String to release.
void free(const String text) @trusted {
	if (text.ptr is null) return;
	assert(validateInvariants(text), "free needs a valid text");

	auto array = fp.dynarray.DynamicArray!char(cast(char*) text.ptr);
	fp.dynarray.free(array);
}


// --- queries and slicing -----------------------------------------------------

/// A D slice over the characters of `text`, keeping its qualifier: a `String`'s recorded size, a D slice as is, or a C string up to its terminator (`strlen`).
/// A C string is never inspected for a fat-pointer header, so any pointer to a NUL-terminated string is safe here.
/// Null gives null.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value (`String`, slice, C string, or null).
///
/// Returns: Non-owning slice over `text`'s bytes, preserving type qualifiers.
///
/// Examples:
/// ---
/// auto text = clone("abc").get;
/// scope(exit) free(text);
/// assert(slice(text) == "abc");
/// assert(slice("literal") == "literal");
/// assert(slice("plain C".ptr) == "plain C");
/// assert(slice(null) is null);
/// ---
auto slice(S)(S text) @trusted if (isStringLike!S) {
	// A literal converts equally well to a pointer and to a slice, so separate overloads would be ambiguous for it.
	static if (is(immutable S == immutable String)) {
		if (text.ptr is null) return text.ptr[0 .. 0];
		assert(validateInvariants(text), "slice leaves the text valid");
		return text.ptr[0 .. fp.pointer.size(text.ptr)];
	} else static if (is(S == typeof(null))) {
		return (char[]).init;
	} else static if (is(S : const(char)[])) {
		return text[];
	} else {
		if (text is null) return text[0 .. 0];
		return text[0 .. core.stdc.string.strlen(text)];
	}
}

/// A D slice over the zero-terminated string `text`, up to its terminator, keeping its qualifier.
/// It is `slice` for a C string, under a name that says so where the argument's type does not.
/// Null gives null.
///
/// Params:
///   text = NUL-terminated C string pointer (may be null).
///
/// Returns: Non-owning slice up to the first NUL byte, or null if `text` is null.
///
/// Examples:
/// ---
/// static immutable char[8] buffer = "ab\0cd\0\0\0";
/// assert(sliceTerminated(buffer.ptr) == "ab");
/// assert(sliceTerminated(buffer.ptr + 3) == "cd");
/// assert(sliceTerminated(cast(const(char)*) null) is null);
/// ---
inout(char)[] sliceTerminated(inout(char)* text) @trusted {
	return text is null ? null : text[0 .. core.stdc.string.strlen(text)];
}

// wrapper: container vocabulary every reader knows
/// The number of characters (bytes) in `text`, excluding the terminator.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to measure.
///
/// Returns: Byte length of `text`, excluding any NUL terminator.
///
/// Examples:
/// ---
/// auto text = clone("four").get;
/// scope(exit) free(text);
/// assert(size(text) == 4);
/// assert(size("abc") == 3);
/// assert(size(null) == 0);
/// ---
size_t size(S)(S text) if (isStringLike!S) {
	return slice(text).length;
}

/// Orders two strings lexicographically by their unsigned bytes, a shorter prefix sorting first: negative, zero, or positive.
///
/// Params:
///   A = String-like type of `first`.
///   B = String-like type of `second`.
///   first = First string-like value to compare.
///   second = Second string-like value to compare.
///
/// Returns: Negative if `first < second`, 0 if equal, positive if `first > second`.
///
/// Examples:
/// ---
/// assert(compare("abc", "abc".ptr) == 0);
/// assert(compare("aa", "b") < 0);
/// assert(compare("ab", "aa") > 0);
/// assert(compare("ab", "abc") < 0);
/// assert(compare(null, "") == 0);
/// ---
int compare(A, B)(A first, B second) @trusted if (isStringLike!A && isStringLike!B) {
	const(char)[] ours = slice(first);
	const(char)[] theirs = slice(second);
	immutable common = ours.size < theirs.size ? ours.size : theirs.size;
	immutable order = common == 0 ? 0 : core.stdc.string.memcmp(ours.ptr, theirs.ptr, common);
	if (order != 0) return order;
	if (ours.size < theirs.size) return -1;
	return ours.size > theirs.size ? 1 : 0;
}

/// Whether `first` and `second` hold the same bytes.
///
/// Params:
///   A = String-like type of `first`.
///   B = String-like type of `second`.
///   first = First string-like value to compare.
///   second = Second string-like value to compare.
///
/// Returns: True if `first` and `second` have identical bytes.
///
/// Examples:
/// ---
/// auto text = clone("same").get;
/// scope(exit) free(text);
/// assert(equal(text, "same"));
/// assert(!equal(text, "different"));
/// ---
bool equal(A, B)(A first, B second) @trusted if (isStringLike!A && isStringLike!B) {
	const(char)[] ours = slice(first);
	const(char)[] theirs = slice(second);
	if (ours.size != theirs.size) return false;
	return ours.size == 0 || core.stdc.string.memcmp(ours.ptr, theirs.ptr, ours.size) == 0;
}

/// Whether `text` satisfies every `String` invariant: null, or a valid `DynamicArray!char` with a trailing NUL byte at `size(text)`.
///
/// Params:
///   text = String handle to validate.
///
/// Returns: True if `text` is null or a valid NUL-terminated dynarray of `char`.
///
/// Examples:
/// ---
/// auto text = clone("ok").get;
/// scope(exit) free(text);
/// assert(validateInvariants(text));
/// assert(validateInvariants(String.init));
/// ---
bool validateInvariants(const String text) @trusted {
	if (text.ptr is null) return true;
	const array = fp.dynarray.DynamicArray!char(cast(char*) text.ptr);
	if (!fp.dynarray.validateInvariants(array)) return false;
	return text.ptr[fp.pointer.size(text.ptr)] == '\0';
}


// --- search ------------------------------------------------------------------

/// The index of the first `needle` (a string or character) in `haystack` at or after `start` (0 by default), or `fp.pointer.notFound`.
///
/// Params:
///   H = String-like type of `haystack`.
///   N = String-like or `char` type of `needle`.
///   haystack = Sequence to search in.
///   needle = Pattern to search for.
///   start = Byte offset in `haystack` from which to start searching.
///
/// Returns: Byte index of the first match, or `fp.pointer.notFound`.
///
/// Examples:
/// ---
/// assert("abcabc".find("bc", 2) == 4);
/// assert("abcabc".find('c') == 2);
/// assert("abc".find("x") == fp.pointer.notFound);
/// assert("abc".find("abc", 4) == fp.pointer.notFound);
/// ---
size_t find(H, N)(H haystack, N needle, size_t start = 0) @trusted if (isStringLike!H && isNeedle!N) {
	const(char)[] text = slice(haystack);
	const(char)[] pattern = needleText(needle);
	if (start > text.size || pattern.size > text.size - start) return fp.pointer.notFound;
	if (pattern.size == 0) return start;

	immutable last = text.size - pattern.size;
	for (size_t at = start; at <= last; ++at) {
		const(char)* hit = cast(const(char)*) core.stdc.string.memchr(text.ptr + at, pattern[0], last - at + 1);
		if (hit is null) break;
		at = hit - text.ptr;
		assert(at >= start, "memchr found the first byte no earlier than where it looked");
		assert(at <= last, "memchr found the first byte where the pattern still fits");
		if (pattern.size == 1 || core.stdc.string.memcmp(hit + 1, pattern.ptr + 1, pattern.size - 1) == 0)
			return at;
	}
	return fp.pointer.notFound;
}

/// The index of the last `needle` (a string or character) in `haystack`, or `fp.pointer.notFound`.
/// An empty `needle` is found at the end.
///
/// Params:
///   H = String-like type of `haystack`.
///   N = String-like or `char` type of `needle`.
///   haystack = Sequence to search in.
///   needle = Pattern to search for.
///
/// Returns: Byte index of the last match, or `fp.pointer.notFound`.
///
/// Examples:
/// ---
/// assert(findLast("a/b/c", '/') == 3);
/// assert(findLast("abcabc", "abc") == 3);
/// assert(findLast("abc", "x") == fp.pointer.notFound);
/// assert(findLast("abc", "") == 3);
/// ---
size_t findLast(H, N)(H haystack, N needle) @trusted if (isStringLike!H && isNeedle!N) {
	const(char)[] text = slice(haystack);
	const(char)[] pattern = needleText(needle);
	if (pattern.size > text.size) return fp.pointer.notFound;

	// `after` is one past the candidate start, so the loop can count down to 0 without wrapping.
	for (size_t after = text.size - pattern.size + 1; after > 0; --after) {
		immutable at = after - 1;
		if (text[at .. at + pattern.size] == pattern) return at;
	}
	return fp.pointer.notFound;
}

// wrapper: container vocabulary every reader knows
/// Whether `needle` (a string or character) occurs in `haystack` at or after `start` (0 by default).
///
/// Params:
///   H = String-like type of `haystack`.
///   N = String-like or `char` type of `needle`.
///   haystack = Sequence to search in.
///   needle = Pattern to search for.
///   start = Byte offset in `haystack` from which to start searching.
///
/// Returns: True if `needle` appears in `haystack` at or after `start`.
///
/// Examples:
/// ---
/// assert(contains("haystack", "st"));
/// assert(contains("haystack", 'k'));
/// assert(!contains("haystack", "hay", 1));
/// ---
bool contains(H, N)(H haystack, N needle, size_t start = 0) if (isStringLike!H && isNeedle!N) {
	return find(haystack, needle, start) != fp.pointer.notFound;
}

/// Whether `needle` (a string or character) occurs in `haystack` starting exactly at `start` (0 by default).
///
/// Params:
///   H = String-like type of `haystack`.
///   N = String-like or `char` type of `needle`.
///   haystack = Sequence to search in.
///   needle = Pattern to search for.
///   start = Byte offset in `haystack` at which `needle` must match.
///
/// Returns: True if `haystack[start .. $]` begins with `needle`.
///
/// Examples:
/// ---
/// assert("prefix".startsWith("pre"));
/// assert("prefix".startsWith('p'));
/// assert("prefix".startsWith("fix", 3));
/// ---
bool startsWith(H, N)(H haystack, N needle, size_t start = 0) @trusted if (isStringLike!H && isNeedle!N) {
	const(char)[] text = slice(haystack);
	const(char)[] pattern = needleText(needle);
	if (start > text.size || pattern.size > text.size - start) return false;
	return text[start .. start + pattern.size] == pattern;
}

/// Whether `haystack` ends with `needle` (a string or character).
///
/// Params:
///   H = String-like type of `haystack`.
///   N = String-like or `char` type of `needle`.
///   haystack = Sequence to search in.
///   needle = Pattern to search for.
///
/// Returns: True if `haystack` ends with `needle`.
///
/// Examples:
/// ---
/// assert("suffix".endsWith("fix"));
/// assert("suffix".endsWith('x'));
/// assert("suffix".endsWith(""));
/// assert(!"suffix".endsWith("suf"));
/// assert("suffix"[0 .. 3].endsWith("suf"));
/// ---
bool endsWith(H, N)(H haystack, N needle) @trusted if (isStringLike!H && isNeedle!N) {
	const(char)[] text = slice(haystack);
	const(char)[] pattern = needleText(needle);
	return pattern.size <= text.size && text[$ - pattern.size .. $] == pattern;
}


// --- views and splitting -----------------------------------------------------

/// `text` without its leading run of bytes in `characters` (ASCII whitespace by default), keeping its qualifier.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to trim.
///   characters = Set of bytes to strip from the start.
///
/// Returns: Sub-slice of `text` without leading bytes from `characters`.
///
/// Examples:
/// ---
/// assert("  \tvalue ".trimStart == "value ");
/// assert("--x".trimStart("-") == "x");
/// ---
auto trimStart(S)(S text, const(char)[] characters = fp.string.ascii.whitespace) if (isStringLike!S) {
	// `auto` keeps `text`'s qualifier, which `slice` preserves.
	auto view = slice(text);
	size_t start = 0;
	while (start < view.size && among(characters, view[start]))
		++start;

	assert(start == view.size || !among(characters, view[start]), "the result starts with a kept byte, or is empty");
	return view[start .. $];
}

/// `text` without its trailing run of bytes in `characters` (ASCII whitespace by default), keeping its qualifier.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to trim.
///   characters = Set of bytes to strip from the end.
///
/// Returns: Sub-slice of `text` without trailing bytes from `characters`.
///
/// Examples:
/// ---
/// assert("value \t\r\n".trimEnd == "value");
/// assert("x--".trimEnd("-") == "x");
/// assert("  ".trimEnd(" ") == "");
/// ---
auto trimEnd(S)(S text, const(char)[] characters = fp.string.ascii.whitespace) if (isStringLike!S) {
	// `auto` keeps `text`'s qualifier, which `slice` preserves.
	auto view = slice(text);
	size_t end = view.size;
	while (end > 0 && among(characters, view[end - 1]))
		--end;

	assert(end == 0 || !among(characters, view[end - 1]), "the result ends with a kept byte, or is empty");
	return view[0 .. end];
}

/// `text` without its leading and trailing runs of bytes in `characters` (ASCII whitespace by default), keeping its qualifier.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to trim.
///   characters = Set of bytes to strip from both ends.
///
/// Returns: Sub-slice of `text` without leading or trailing bytes from `characters`.
///
/// Examples:
/// ---
/// assert("  value \t".trim == "value");
/// assert("--x-".trim("-") == "x");
/// assert(" \n ".trim == "");
/// ---
auto trim(S)(S text, const(char)[] characters = fp.string.ascii.whitespace) if (isStringLike!S) {
	// `auto` keeps `text`'s qualifier, which `slice` preserves.
	auto view = slice(text);
	size_t start = 0;
	size_t end = view.size;
	while (start < end && among(characters, view[start]))
		++start;
	while (end > start && among(characters, view[end - 1]))
		--end;

	assert(start <= end, "start offset does not exceed end offset");
	assert(end <= view.size, "the result lies within text");
	assert(start == end || !among(characters, view[start]), "the result starts with a kept byte, or is empty");
	assert(start == end || !among(characters, view[end - 1]), "the result ends with a kept byte, or is empty");
	return view[start .. end];
}

/// Splits `text` on every occurrence of non-empty `delimiter` into a new `DynamicArray!(const(char)[])` of slices into `text`.
/// Free the returned dynarray with `fp.dynarray.free`; returns a null dynarray on refused allocation.
///
/// Params:
///   S = String-like type of `text`.
///   D = String-like or `char` type of `delimiter`.
///   text = String-like value to split.
///   delimiter = Non-empty string or character separator.
///
/// Returns: Newly allocated `DynamicArray!(const(char)[])` of segments, or null on refusal.
///
/// Examples:
/// ---
/// import fp.dynarray : free, size;
/// auto parts = "a,b,,c".split(",");
/// scope(exit) parts.free();
/// assert(parts.size == 4);
/// assert(parts[0] == "a");
/// assert(parts[2] == "");
/// assert(parts[3] == "c");
/// ---
fp.dynarray.DynamicArray!(const(char)[]) split(S, D)(S text, D delimiter) @trusted if (isStringLike!S && isNeedle!D) {
	assert(needleText(delimiter).size > 0, "the delimiter must not be empty");

	const(char)[] view = slice(text);
	const(char)[] pattern = needleText(delimiter);
	fp.dynarray.DynamicArray!(const(char)[]) result;
	size_t start = 0;
	while (true) {
		immutable position = find(view, pattern, start);
		immutable end = position == fp.pointer.notFound ? view.size : position;
		if (!fp.dynarray.pushBack(result, view[start .. end])) {
			fp.dynarray.free(result);
			return typeof(result).init;
		}
		if (position == fp.pointer.notFound) break;
		start = position + pattern.size;
		assert(start <= view.size, "the next segment starts within text");
	}

	assert(fp.dynarray.size(result) > 0, "there is always at least one segment");
	const(char)[] last = *fp.dynarray.back(result);
	assert(last.ptr + last.length == view.ptr + view.size, "the last segment ends where text ends");
	return result;
}


// --- lines -------------------------------------------------------------------

/// Whether a line break ends at byte `at` of `text`: true at `\n`, and at `\r` not followed by `\n`.
///
/// Params:
///   text = Text slice to inspect.
///   at = Byte offset to test.
///
/// Returns: True if byte `at` terminates a line (`\n`, or `\r` not before `\n`).
///
/// Examples:
/// ---
/// assert(breaksLine("a\nb", 1));
/// assert(breaksLine("a\rb", 1));
/// assert(breaksLine("a\r", 1));
/// assert(!breaksLine("a\r\nb", 1));
/// assert(breaksLine("a\r\nb", 2));
/// assert(!breaksLine("ab", 0));
/// ---
bool breaksLine(const(char)[] text, size_t at) {
	assert(at < text.size, "at must index a byte of text");

	if (text[at] == '\n') return true;
	return text[at] == '\r' && (at + 1 == text.size || text[at + 1] != '\n');
}

/// The number of line breaks in `text`, as `breaksLine` counts them.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to scan.
///
/// Returns: Total number of line breaks in `text`.
///
/// Examples:
/// ---
/// assert(lineBreakCount("a\nb\r\nc\rd") == 3);
/// assert(lineBreakCount("") == 0);
/// assert(lineBreakCount("a\n") == 1);
/// ---
size_t lineBreakCount(S)(S text) if (isStringLike!S) {
	const(char)[] view = slice(text);
	size_t count = 0;
	foreach (at; 0 .. view.size)
		if (breaksLine(view, at)) ++count;

	assert(count <= view.size, "a line break takes at least one byte");
	return count;
}

/// The 0-based line byte `at` of `text` lies on (number of line breaks before it).
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to scan.
///   at = Byte offset whose line is wanted (`<= size(text)`).
///
/// Returns: Zero-based line number containing byte offset `at`.
///
/// Examples:
/// ---
/// assert(lineOf("a\nbc\n", 0) == 0);
/// assert(lineOf("a\nbc\n", 2) == 1);
/// assert(lineOf("a\nbc\n", 5) == 2);
/// assert(lineOf("a\r\nb", 1) == 0);
/// assert(lineOf("a\r\nb", 3) == 1);
/// ---
size_t lineOf(S)(S text, size_t at) if (isStringLike!S) {
	assert(at <= size(text), "at must lie within text or at its end");

	const(char)[] view = slice(text);
	size_t line = 0;
	foreach (i; 0 .. at)
		if (breaksLine(view, i)) ++line;

	assert(line <= at, "each line break before at takes a byte");
	return line;
}

/// The byte offset where 0-based line `line` of `text` starts, or `fp.pointer.notFound` if `text` has fewer lines.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to scan.
///   line = Zero-based line number.
///
/// Returns: Starting byte offset of `line`, or `fp.pointer.notFound` if out of range.
///
/// Examples:
/// ---
/// assert(lineStart("a\nbc\n", 0) == 0);
/// assert(lineStart("a\nbc\n", 1) == 2);
/// assert(lineStart("a\nbc\n", 2) == 5);
/// assert(lineStart("a\nbc\n", 3) == fp.pointer.notFound);
/// ---
size_t lineStart(S)(S text, size_t line) if (isStringLike!S) {
	if (line == 0) return 0;

	const(char)[] view = slice(text);
	size_t breaksSeen = 0;
	foreach (at; 0 .. view.size) {
		if (!breaksLine(view, at)) continue;
		++breaksSeen;
		if (breaksSeen == line) return at + 1;
	}
	return fp.pointer.notFound;
}

/// Where the line holding byte `start` of `text` ends: the offset of the line break after `start`, or `size(text)`.
///
/// Params:
///   S = String-like type of `text`.
///   text = String-like value to scan.
///   start = Byte offset within the target line.
///
/// Returns: Byte offset of the line break ending that line, or `size(text)`.
///
/// Examples:
/// ---
/// assert(lineEnd("ab\r\ncd", 0) == 2);
/// assert(lineEnd("ab\r\ncd", 4) == 6);
/// assert(lineEnd("a\nb", 1) == 1);
/// ---
size_t lineEnd(S)(S text, size_t start) if (isStringLike!S) {
	assert(start <= size(text), "start must lie within text or at its end");

	const(char)[] view = slice(text);
	foreach (at; start .. view.size)
		if (view[at] == '\n' || view[at] == '\r') return at;

	assert(find(view, '\n', start) == fp.pointer.notFound, "no line feed follows start");
	assert(find(view, '\r', start) == fp.pointer.notFound, "no carriage return follows start");
	return view.size;
}


// --- growth and formatting ---------------------------------------------------

/// Appends `addition` to `text`, which may be empty.
/// Returns false if `text` could not grow, leaving it unchanged.
///
/// Params:
///   S = String-like type of `addition`.
///   text = Destination `String` appended to in place.
///   addition = String-like value appended onto `text`, which may view `text` itself.
///
/// Returns: True on success, or false if `text` could not grow.
///
/// Examples:
/// ---
/// String text;
/// scope(exit) free(text);
/// assert(concatenate(text, "ab"));
/// assert(concatenate(text, "cd".ptr));
/// assert(concatenate(text, ""));
/// assert(equal(text, "abcd"));
/// ---
bool concatenate(S)(ref String text, S addition) @trusted if (isStringLike!S) {
	assert(validateInvariants(text), "concatenate needs a valid text");

	const(char)[] view = slice(addition);
	if (view.size == 0) return true;

	immutable before = size(text);
	auto array = fp.dynarray.DynamicArray!char(text.ptr);
	if (!fp.dynarray.concatenate(array, view)) {
		assert(size(text) == before, "a refused append leaves text alone");
		return false;
	}
	text.ptr = array.ptr;
	// The NUL written at allocation sits at the end of capacity, which may run past the string.
	text.ptr[fp.dynarray.size(array)] = '\0';

	assert(validateInvariants(text), "concatenate leaves the text valid");
	assert(size(text) == before + view.size, "text grew by exactly the addition");
	return true;
}

/// Appends every piece to `text`: slices, `String`s, C strings, and characters (`wchar`/`dchar` UTF-8 encoded, invalid as U+FFFD).
/// A piece may view `text` itself.
/// Returns false if an allocation was refused, leaving `text` as it was.
///
/// Params:
///   Args = Types of the pieces.
///   text = Destination `String` appended to in place.
///   pieces = Variadic strings, characters, and numbers to append.
///
/// Returns: True on success, or false on refusal leaving `text` unchanged.
///
/// Examples:
/// ---
/// String s;
/// scope(exit) free(s);
/// assert(append(s, "line ", "42", ": ", '!', '€'));
/// assert(equal(s, "line 42: !€"));
/// assert(append(s, 'x'));
/// assert(equal(s, "line 42: !€x"));
/// ---
bool append(Args...)(ref String text, Args pieces) @trusted {
	assert(validateInvariants(text), "append needs a valid text");

	// An earlier piece may move `text`, so pieces viewing it are copied before any is appended.
	const(char)[][Args.length] views;
	String[Args.length] copies;
	scope(exit) foreach (ref copy; copies) free(copy);
	static foreach (i, A; Args) {
		static if (isStringLike!A) {
			views[i] = slice(pieces[i]);
			if (fp.dynarray.overlaps(text.ptr, views[i])) {
				if (!cloneInto(copies[i], views[i])) return false;
				views[i] = slice(copies[i]);
			}
		}
	}

	immutable wasNull = text.isNull;
	immutable before = size(text);
	static foreach (i, A; Args) {{
		static if (isStringLike!A) {
			immutable appended = appendPiece(text, views[i]);
		} else {
			immutable appended = appendPiece(text, pieces[i]);
		}
		if (!appended) {
			truncate(text, before, wasNull);
			return false;
		}
	}}

	assert(validateInvariants(text), "append leaves the text valid");
	assert(size(text) >= before, "appending never shortens text");
	return true;
}

/// A new `String` of every piece, as `append` writes them; empty when every piece is empty.
/// Returns a null `Nullable` if an allocation was refused.
///
/// Params:
///   Args = Types of the pieces.
///   pieces = Variadic strings, characters, and numbers to join.
///
/// Returns: New `String` holding the joined pieces, or an empty `Nullable` on refusal.
///
/// Examples:
/// ---
/// auto s = joined("n=", '7', "!").get;
/// scope(exit) free(s);
/// assert(equal(s, "n=7!"));
/// assert(joined("").get.isNull);
/// ---
std.typecons.Nullable!String joined(Args...)(Args pieces) {
	String out_;
	if (!append(out_, pieces)) {
		assert(out_.isNull, "a refused join allocates nothing that outlives it");
		return typeof(return).init;
	}

	assert(validateInvariants(out_), "joined leaves the output valid");
	return typeof(return)(out_);
}

/// A new `String` formatted by `vsnprintf`, empty if the result is empty.
/// A slice or `String` argument may stand where `%s` expects a C string.
/// Returns a null `Nullable` if `vsnprintf` rejected the format or an allocation was refused.
///
/// Params:
///   Args = Types of the formatted values.
///   pattern = `printf`-style format string.
///   arguments = Values formatted according to `pattern`.
///
/// Returns: New formatted `String`, or an empty `Nullable` on format error or refusal.
///
/// Examples:
/// ---
/// auto text = format("%d-%s-%s", 7, "slice", "C string".ptr).get;
/// scope(exit) free(text);
/// assert(equal(text, "7-slice-C string"));
/// assert(format("").get.isNull);
/// ---
std.typecons.Nullable!String format(Args...)(const char* pattern, Args arguments) @trusted {
	cArgumentTypes!Args cArguments;
	String[Args.length] ownedCopies;
	scope(exit) foreach (ref copy; ownedCopies) free(copy);

	static foreach (i, A; Args) {
		static if (is(immutable A == immutable String)) {
			assert(validateInvariants(arguments[i]), "format needs valid String arguments");
			cArguments[i] = arguments[i].ptr is null ? "".ptr : arguments[i].ptr;
		} else static if (isSliceArgument!A) {
			if (arguments[i].size == 0) {
				cArguments[i] = "".ptr;
			} else {
				if (!cloneInto(ownedCopies[i], arguments[i])) return typeof(return).init;
				cArguments[i] = ownedCopies[i].ptr;
			}
		} else {
			cArguments[i] = arguments[i];
		}
	}
	return formatC(pattern, cArguments);
}


// --- editing -----------------------------------------------------------------

/// Repeats `text` so it holds `times` copies of itself; `times` 0 frees it.
/// Returns false on refusal or overflow, leaving `text` unchanged.
///
/// Params:
///   text = Destination `String` repeated in place.
///   times = Number of repetitions (0 frees `text`).
///
/// Returns: True on success, or false on overflow or refusal leaving `text` unchanged.
///
/// Examples:
/// ---
/// auto text = clone("ab").get;
/// scope(exit) free(text);
/// assert(repeat(text, 3));
/// assert(equal(text, "ababab"));
/// ---
bool repeat(ref String text, size_t times) @trusted {
	assert(validateInvariants(text), "repeat needs a valid text");

	if (times == 0) {
		free(text);
		return true;
	}

	immutable once = size(text);
	if (once == 0 || times == 1) return true;
	if (times > size_t.max / once) return false;
	immutable total = once * times;

	auto array = fp.dynarray.DynamicArray!char(text.ptr);
	if (fp.dynarray.growToSize(array, total) is null) return false;
	text.ptr = array.ptr;

	foreach (copy; 1 .. times)
		core.stdc.string.memcpy(text.ptr + copy * once, text.ptr, once);
	text.ptr[total] = '\0';

	assert(validateInvariants(text), "repeat leaves the text valid");
	assert(size(text) == total, "text holds exactly times copies");
	return true;
}

/// Replaces `count` bytes of `text` starting at `start` with `replacement`, which may view `text` itself.
/// Returns false if an allocation was refused, leaving `text` unchanged.
///
/// Params:
///   S = String-like type of `replacement`.
///   text = Destination `String` edited in place.
///   start = Starting byte offset of the replaced range.
///   count = Number of bytes to replace.
///   replacement = String-like value inserted in place of `text[start .. start + count]`.
///
/// Returns: True on success, or false on refusal leaving `text` unchanged.
///
/// Examples:
/// ---
/// auto text = clone("Hello World").get;
/// scope(exit) free(text);
/// assert(replaceRange(text, 6, 5, "Bob"));
/// assert(equal(text, "Hello Bob"));
/// ---
bool replaceRange(S)(ref String text, size_t start, size_t count, S replacement) @trusted if (isStringLike!S) {
	assert(validateInvariants(text), "replaceRange needs a valid text");
	assert(count <= size(text), "the replaced range is no longer than text");
	assert(start <= size(text) - count, "the replaced range lies within text");

	const(char)[] with_ = slice(replacement);
	immutable before = size(text);
	immutable end = start + count;
	auto array = fp.dynarray.DynamicArray!char(text.ptr);

	if (count > with_.size) {
		if (with_.size != 0)
			core.stdc.string.memmove(array.ptr + start, with_.ptr, with_.size);
		cast(void) fp.dynarray.removeRange(array, start + with_.size, count - with_.size);
	} else if (with_.size > count) {
		// Growing may free a `replacement` viewing `text`, and shifting moves its bytes, so copy it first.
		String copy;
		scope(exit) free(copy);
		if (fp.dynarray.overlaps(array.ptr, with_)) {
			if (!cloneInto(copy, with_)) return false;
			with_ = slice(copy);
		}
		if (fp.dynarray.grow(array, with_.size - count) is null) return false;
		core.stdc.string.memmove(array.ptr + start + with_.size, array.ptr + end, before - end);
		core.stdc.string.memcpy(array.ptr + start, with_.ptr, with_.size);
	} else if (with_.size != 0) {
		core.stdc.string.memmove(array.ptr + start, with_.ptr, with_.size);
	}

	text.ptr = array.ptr;
	if (text.ptr !is null) text.ptr[fp.dynarray.size(array)] = '\0';

	assert(validateInvariants(text), "replaceRange leaves the text valid");
	assert(size(text) == before - count + with_.size, "text changed size by the replacement's difference");
	return true;
}

/// Replaces the first `needle` at or after `start` (0 by default) in `text` with `replacement`.
/// Returns where it was found, `fp.pointer.notFound`, or `fp.pointer.allocationRefused` on refusal, which leaves `text` unchanged.
///
/// Params:
///   N = String-like or `char` type of `needle`.
///   R = String-like type of `replacement`.
///   text = Destination `String` edited in place.
///   needle = Pattern to search for.
///   replacement = String-like value replacing the first match.
///   start = Byte offset from which to search.
///
/// Returns: Byte index of the replaced match, `notFound`, or `allocationRefused` leaving `text` unchanged.
///
/// Examples:
/// ---
/// static import fp.pointer;
/// auto text = clone("a-b-c").get;
/// scope(exit) free(text);
/// assert(replaceFirst(text, "-", "+") == 1);
/// assert(equal(text, "a+b-c"));
/// assert(replaceFirst(text, "x", "+") == fp.pointer.notFound);
/// ---
size_t replaceFirst(N, R)(ref String text, N needle, R replacement, size_t start = 0) if (isNeedle!N && isStringLike!R) {
	assert(validateInvariants(text), "replaceFirst needs a valid text");

	const(char)[] pattern = needleText(needle);
	immutable at = find(text, pattern, start);
	if (at == fp.pointer.notFound) return at;

	assert(at >= start, "find never matches before start");
	assert(at + pattern.size <= size(text), "index or range is within container bounds");
	if (!replaceRange(text, at, pattern.size, replacement))
		return fp.pointer.allocationRefused;
	return at;
}

/// Replaces every non-empty `needle` at or after `start` (0 by default) in `text` with `replacement`, never rescanning replaced text.
/// Either argument may view `text` itself.
/// Returns false if an allocation was refused, leaving `text` unchanged.
///
/// Params:
///   N = String-like or `char` type of `needle`.
///   R = String-like type of `replacement`.
///   text = Destination `String` edited in place.
///   needle = Pattern to search for.
///   replacement = String-like value replacing every match.
///   start = Byte offset from which to start replacing.
///
/// Returns: True on success, or false on refusal leaving `text` unchanged.
///
/// Examples:
/// ---
/// auto text = clone("a-b-c").get;
/// scope(exit) free(text);
/// assert(replaceAll(text, '-', "--"));
/// assert(equal(text, "a--b--c"));
/// ---
bool replaceAll(N, R)(ref String text, N needle, R replacement, size_t start = 0) @trusted if (isNeedle!N && isStringLike!R) {
	assert(validateInvariants(text), "replaceAll needs a valid text");
	assert(needleText(needle).size > 0, "the needle must not be empty");

	const(char)[] source = slice(text);
	const(char)[] pattern = needleText(needle);
	const(char)[] with_ = slice(replacement);
	size_t at = find(source, pattern, start);
	if (at == fp.pointer.notFound) return true;

	// Build apart and swap in so `text`, and any argument viewing it, stays unchanged throughout.
	String out_;
	size_t copied = 0;
	for (; at != fp.pointer.notFound; at = find(source, pattern, copied)) {
		if (!concatenate(out_, source[copied .. at]) || !concatenate(out_, with_)) {
			free(out_);
			return false;
		}
		copied = at + pattern.size;
	}
	if (!concatenate(out_, source[copied .. $])) {
		free(out_);
		return false;
	}

	free(text);
	text = out_;

	assert(validateInvariants(text), "replaceAll leaves the text valid");
	return true;
}


// --- package helpers ---------------------------------------------------------

/// A NUL-terminated copy of `text` for a C API: in `small` when it fits with its terminator, otherwise in `copy`, which must be null and which the caller frees.
/// Returns null if that copy was refused.
package(fp) char* terminatedCopy(const(char)[] text, char[] small, ref String copy) @trusted {
	assert(copy.isNull, "the copy must start empty, so nothing it held is lost");

	if (text.length < small.length) {
		core.stdc.string.memcpy(small.ptr, text.ptr, text.length);
		small[text.length] = '\0';
		return small.ptr;
	}
	if (!cloneInto(copy, text)) return null;

	assert(copy.ptr[text.length] == '\0', "a String is NUL-terminated");
	return copy.ptr;
}


// --- helpers -----------------------------------------------------------------

private enum bool isNeedle(N) = isStringLike!N || is(immutable N == immutable char);

private const(char)[] needleText(N)(return ref N needle) @trusted {
	static if (isStringLike!N) return slice(needle);
	else return (&needle)[0 .. 1];
}

private bool among(const(char)[] characters, char character) {
	foreach (candidate; characters)
		if (candidate == character) return true;
	return false;
}

// Copies `text` into `destination`, which must be null; false on refusal, leaving it null.
private bool cloneInto(ref String destination, const(char)[] text) {
	assert(destination.isNull, "the destination must hold nothing");

	// Declared, then assigned: the `.get` below moves out of it, which D-Scanner's could-be-const check does not see.
	std.typecons.Nullable!String cloned;
	cloned = clone(text);
	if (cloned.isNull) return false;
	destination = cloned.get;
	return true;
}

// Cuts `text` back to its first `before` bytes after a refused append, freeing it if it was null before.
private void truncate(ref String text, size_t before, bool wasNull) @trusted {
	if (wasNull) {
		free(text);
	} else {
		auto array = fp.dynarray.DynamicArray!char(text.ptr);
		cast(void) fp.dynarray.removeLast(array, size(text) - before);
		text.ptr = array.ptr;
		text.ptr[before] = '\0';
	}

	assert(validateInvariants(text), "truncate leaves the text valid");
	assert(size(text) == before, "text is back to its size before the append");
}

private bool appendPiece(T)(ref String text, T piece) @trusted {
	static if (isStringLike!T) {
		return concatenate(text, slice(piece));
	} else static if (is(immutable T == immutable char)) {
		return concatenate(text, (&piece)[0 .. 1]);
	} else static if (is(immutable T == immutable wchar) || is(immutable T == immutable dchar)) {
		char[fp.string.utf.maxSequenceSize] buffer;
		auto encoded = fp.string.utf.encode(piece, buffer);
		if (encoded.size == 0) encoded = fp.string.utf.encode(fp.string.utf.replacementCharacter, buffer);
		assert(encoded.size > 0, "the replacement character always encodes");
		return concatenate(text, buffer[0 .. encoded.size]);
	} else static assert(0, "fp.string: cannot append a " ~ T.stringof);
}

private enum bool isSliceArgument(T) = isStringLike!T && !is(T : const(char)*) && !is(immutable T == immutable String);

private alias aliasSeq(T...) = T;

private template cArgumentTypes(Args...) {
	static if (Args.length == 0)
		alias cArgumentTypes = Args;
	else static if (isSliceArgument!(Args[0]) || is(immutable Args[0] == immutable String))
		alias cArgumentTypes = aliasSeq!(const(char)*, cArgumentTypes!(Args[1 .. $]));
	else
		alias cArgumentTypes = aliasSeq!(typeof(cast() Args[0].init), cArgumentTypes!(Args[1 .. $]));
}

// The formatted `String`, or null if `vsnprintf` rejected the format or the allocation was refused.
private extern (C) std.typecons.Nullable!String formatC(const char* pattern, ...) @trusted {
	core.stdc.stdarg.va_list sizing;
	core.stdc.stdarg.va_start(sizing, pattern);
	immutable needed = core.stdc.stdio.vsnprintf(null, 0, pattern, sizing);
	core.stdc.stdarg.va_end(sizing);
	if (needed < 0) return typeof(return).init;
	if (needed == 0) return typeof(return)(String.init);

	fp.dynarray.DynamicArray!char out_;
	if (fp.dynarray.growToSize(out_, needed) is null) return typeof(return).init;
	core.stdc.stdarg.va_list arguments;
	core.stdc.stdarg.va_start(arguments, pattern);
	immutable written = core.stdc.stdio.vsnprintf(out_.ptr, needed + 1, pattern, arguments);
	core.stdc.stdarg.va_end(arguments);

	assert(written == needed, "the second pass writes what the first measured");
	assert(out_.ptr[needed] == '\0', "vsnprintf terminated the string");
	assert(validateInvariants(String(out_.ptr)), "the result is a well-formed string");
	return typeof(return)(String(out_.ptr));
}


// --- tests -------------------------------------------------------------------

@system unittest {
	auto dynamic = clone("abc").get;
	scope(exit) free(dynamic);
	assert(validateInvariants(dynamic), "a clone is a well-formed string");
	assert(size(dynamic) == 3, "a clone holds every byte");
	assert(dynamic.ptr[3] == '\0', "a clone is NUL-terminated");
	assert(clone(null).get.isNull, "cloning null gives the empty string");
	assert(clone(String.init).get.isNull, "cloning the empty string gives the empty string");

	const rationed = fp.testing.limitAllocations(0);
	assert(clone("x").isNull, "cloning is refused with no allocation allowed");
	assert(clone("").get.isNull, "cloning the empty string needs no allocation");
	fp.testing.restoreAllocator(rationed);

	String nullText;
	free(nullText);
	assert(nullText.isNull, "freeing the empty string leaves it null");

	// A string cannot be copied onto itself or onto another handle to the same allocation.
	static if (fp.testing.catchesAborts) {
		String alias_ = dynamic;
		assert(fp.testing.aborts(() { cast(void) dynamic.copyTo(alias_); }), "copying onto a handle sharing the allocation is rejected");
		assert(fp.testing.aborts(() { cast(void) dynamic.copyTo(dynamic); }), "copying a string onto itself is rejected");
	}
}

@system unittest {
	char[5] hello = "hello";
	assert(slice(hello[]) == "hello", "a mutable slice is viewed as is");
	assert(slice(null) is null, "null slices to null");
	assert(slice("hello") == "hello", "a literal is viewed as is");
	static assert(is(typeof(slice("hello")) == string), "slicing a literal keeps it immutable");
	static assert(is(typeof(slice(hello[])) == char[]), "slicing a mutable slice keeps it mutable");
	assert(slice(cast(const(char)*) null) is null, "a null C string slices to null");
	assert(slice("C string".ptr) == "C string", "a C string is measured to its terminator");

	auto owned = clone("fp string").get;
	scope(exit) free(owned);
	assert(sliceTerminated(owned.ptr) == "fp string", "a String's pointer is a C string");
	assert(sliceTerminated(cast(char*) null) is null, "a null C string slices to null");
	static assert(is(typeof(sliceTerminated(owned.ptr)) == char[]), "sliceTerminated keeps a mutable pointer mutable");
	static assert(is(typeof(sliceTerminated("C".ptr)) == immutable(char)[]), "sliceTerminated keeps an immutable pointer immutable");
	assert(owned[0] == 'f', "a String indexes its bytes");
	assert(owned[3 .. $] == "string", "a String slices its bytes");
	assert(owned[] == "fp string", "a String slices whole");

	// A C string is measured by its terminator, never by the bytes before it, even when those look like a fat-pointer header.
	align(16) ubyte[64] buffer;
	enum offset = 32;
	auto fake = cast(fp.pointer.Header*)(buffer.ptr + offset - fp.pointer.Header.sizeof);
	fake.type = fp.pointer.PointerType.heap;
	fake.size = 2;
	core.stdc.string.memcpy(buffer.ptr + offset, "hello".ptr, 6);
	const(char)* inside = cast(const(char)*)(buffer.ptr + offset);
	assert(size(inside) == 5, "a C string is measured with strlen");
	assert(equal(inside, "hello"), "a C string compares by its whole text");
}

@system unittest {
	char[3] buffer = "abc";
	auto dynamic = clone(buffer[]).get;
	scope(exit) free(dynamic);
	const String constant = dynamic;
	immutable(char)* literal = "abc".ptr;
	const(char)[] view = buffer[];
	assert(equal(dynamic, constant), "a String equals a const handle to itself");
	assert(equal(constant, literal), "a String equals a C string with its text");
	assert(equal(literal, view), "a C string equals a slice with its text");
	assert(equal(view, "abc"), "a slice equals a literal with its text");
	assert(equal(null, ""), "null equals the empty literal");
	assert(equal(String.init, null), "the empty String equals null");
	assert(compare(null, "a") < 0, "null sorts before any text");
	assert(size(dynamic) == 3, "size counts a String's bytes");
	assert(size(constant) == 3, "size counts a const String's bytes");
	assert(size(view) == 3, "size counts a slice's bytes");
	// The `fp.lifecycle` hooks compare and hash by content, so a container of strings finds an equal one.
	static import fp.lifecycle;
	auto twin = clone("abc").get;
	scope(exit) free(twin);
	assert(fp.lifecycle.equal(dynamic, twin), "equal Strings are equal through the lifecycle hook");
	assert(fp.lifecycle.contentHash(dynamic) == fp.lifecycle.contentHash(twin), "equal Strings hash alike");

	assert(compare("Hello World", "Hello World") == 0, "equal text compares as 0");
	assert(compare("Hello World", "Hello World!") < 0, "a prefix sorts first");
	assert(compare("Hello World!", "Hello World") > 0, "a longer text sorts after its prefix");
	assert(compare("b", "aa") > 0, "the first differing byte decides");
	assert(compare("\xFF", "\x01") > 0, "bytes compare unsigned");
	assert(!equal("ab", "abc"), "texts of different lengths differ");
	assert(!equal("abc", "abd"), "texts differing in one byte differ");
}

@system unittest {
	auto bang = clone("Hello World!").get;
	scope(exit) free(bang);
	assert(find(bang, "World!") == 6, "find locates a suffix");
	assert(contains(bang, "World!"), "contains sees a suffix");
	assert(find(bang, "zzz") == fp.pointer.notFound, "find reports an absent pattern");
	assert(!contains(bang, "zzz"), "contains reports an absent pattern");
	assert(find(bang, "", size(bang)) == size(bang), "an empty pattern is found at start, even at the end");
	assert(find(bang, "", 100) == fp.pointer.notFound, "a start past the end finds nothing");
	assert(find(bang, '!') == 11, "find locates a character");
	assert(find(bang, 'o', 5) == 7, "find skips matches before start");
	assert(find(bang, 'o', 8) == fp.pointer.notFound, "find reports no match after start");
	assert(find("aab", "ab") == 1, "a partial match does not hide a later one");
	assert(find("ababac", "abac") == 2, "overlapping candidates are each tried");
	assert(find("abc", "c", 2) == 2, "a match exactly at start is found");
	assert(find("abc", "bc", 2) == fp.pointer.notFound, "a pattern running past the end is not found");
	assert(startsWith(bang, "Hello"), "startsWith sees a prefix");
	assert(endsWith(bang, "World!"), "endsWith sees a suffix");
	assert(!endsWith(bang, "World"), "endsWith rejects a non-suffix");
	assert(startsWith(bang, "", size(bang)), "the empty pattern starts at the end");
	assert(!startsWith(bang, "", 100), "nothing starts past the end");
	assert(!startsWith(bang, "", size_t.max), "nothing starts at size_t.max");
	assert(!startsWith("", 'a'), "the empty string starts with nothing");
	assert(!endsWith("", 'a'), "the empty string ends with nothing");
	assert(!endsWith("ab", "abc"), "a longer pattern is not a suffix");
	assert(findLast("", "") == 0, "the empty pattern is found at the end of the empty string");
	assert(findLast("", 'a') == fp.pointer.notFound, "nothing is found in the empty string");
	assert(findLast("aaa", "aa") == 1, "findLast finds the last overlapping match");
	assert(findLast("abcab", "abd") == fp.pointer.notFound, "findLast reports an absent pattern");

	auto words = clone("one two one").get;
	scope(exit) free(words);
	const(char)[] one = words[0 .. 3];
	assert(find(words, one, 1) == 8, "a pattern viewing the haystack is found later on");
	assert(contains(slice(words), "two".ptr), "a C string needle is found");
	assert(findLast(words, one) == 8, "findLast finds the last occurrence of a viewing pattern");
	assert(startsWith(slice(words), one), "a text starts with a view of its own start");
	assert(endsWith(words, one), "a text ends with a view of its own start when they match");
}

@system unittest {
	static assert(is(typeof(trim("x")) == string), "trimming a literal keeps it immutable");
	static assert(is(typeof(trimStart(cast(char[]) null)) == char[]), "trimming a mutable slice keeps it mutable");
	assert(trim("") == "", "trimming the empty string gives it back");
	assert(trim(null) == "", "trimming null gives the empty string");
	assert(trimStart("   ") == "", "an all-space text trims to nothing");
	assert(trimEnd("a b") == "a b", "inner spaces stay");
	assert(trimEnd("ab\t \t", " \t") == "ab", "a mixed run of the given characters is trimmed");
	assert(trim("ab", "") == "ab", "trimming no characters changes nothing");
	assert(trim("\v\fa\f\v") == "a", "vertical tab and form feed are whitespace");
	auto padded = clone(" x ").get;
	scope(exit) free(padded);
	assert(trim(padded) == "x", "a String trims like a slice");
	assert(trim(padded).ptr is padded.ptr + 1, "trimming views the String without copying");

	auto parts = split("a,bb,,ccc", ',');
	scope(exit) fp.dynarray.free(parts);
	assert(fp.dynarray.size(parts) == 4, "split makes one segment per delimiter plus one");
	assert(parts[0] == "a", "the first segment comes before the first delimiter");
	assert(parts[1] == "bb", "segments come in order");
	assert(parts[2] == "", "adjacent delimiters make an empty segment");
	assert(parts[3] == "ccc", "the last segment runs to the end");

	auto colons = clone("a::bb::ccc").get;
	scope(exit) free(colons);
	auto delimiter = clone("::").get;
	scope(exit) free(delimiter);
	auto byString = split(colons, delimiter);
	scope(exit) fp.dynarray.free(byString);
	assert(fp.dynarray.size(byString) == 3, "a multi-byte delimiter splits like a character");
	assert(byString[0] == "a", "the first segment comes before the first delimiter");
	assert(byString[1] == "bb", "segments come in order");
	assert(byString[2] == "ccc", "the last segment runs to the end");

	auto whole = split("no-delimiter-here", ",");
	scope(exit) fp.dynarray.free(whole);
	assert(fp.dynarray.size(whole) == 1, "text without the delimiter is one segment");
	assert(whole[0] == "no-delimiter-here", "that segment is the whole text");

	const rationed = fp.testing.limitAllocations(1);
	assert(split("a,b,c", ",").isNull, "a split refused partway gives a null array");
	fp.testing.restoreAllocator(rationed);
}

@system unittest {
	static immutable string text = "one\r\ntwo\n\rthree\r\r\nfour\n";
	assert(lineBreakCount(text) == 6, "CRLF counts once, lone CR and LF once each");
	size_t line = 0;
	foreach (at; 0 .. text.size + 1) {
		assert(lineOf(text, at) == line, "lineOf counts the breaks before at");
		if (at < text.size && breaksLine(text, at)) {
			++line;
			assert(lineStart(text, line) == at + 1, "a line starts just after the break before it");
		}
	}
	assert(line == lineBreakCount(text), "walking the text met every break");
	assert(lineStart(text, line + 1) == fp.pointer.notFound, "there is no line past the last break");
	foreach (i; 0 .. line + 1) {
		immutable start = lineStart(text, i);
		immutable end = lineEnd(text, start);
		immutable next = i == line ? text.size : lineStart(text, i + 1);
		assert(start <= end, "a line ends no earlier than it starts");
		assert(end <= next, "a line ends before the next starts");
		assert(trimEnd(text[start .. next], "\r\n") == text[start .. end], "a line's end is where its break characters begin");
	}
	assert(lineEnd("", 0) == 0, "the empty text's only line ends at 0");
	assert(lineOf("", 0) == 0, "the end of the empty text is on line 0");
	assert(lineStart("", 0) == 0, "line 0 always starts at 0");
	assert(lineStart("", 1) == fp.pointer.notFound, "the empty text has no line 1");
}

@system unittest {
	String text;
	scope(exit) free(text);
	foreach (character; "abc")
		assert(append(text, character), "appending a character succeeds");
	assert(slice(text) == "abc", "characters are appended in order");
	assert(text.ptr[3] == '\0', "the text stays NUL-terminated");
	assert(concatenate(text, "!"), "concatenating a small piece succeeds");
	assert(concatenate(text, " bob"), "concatenating a small piece succeeds");
	assert(equal(text, "abc! bob"), "concatenation appends in order");
	assert(append(text, ""), "appending nothing succeeds");
	assert(concatenate(text, ""), "concatenating nothing succeeds");
	assert(equal(text, "abc! bob"), "empty pieces change nothing");

	// Characters are appended as text, not as their numeric values.
	auto characters = joined('a', cast(const char) 'b', wchar('é'), dchar(0x1F600), cast(wchar) 0xD800, cast(dchar) 0x110000).get;
	scope(exit) free(characters);
	assert(slice(characters) == "abé\U0001F600��", "characters encode as UTF-8, unencodable ones as U+FFFD");

	auto rationed = fp.testing.limitAllocations(0);
	assert(joined("x").isNull, "string operation produced expected result");
	fp.testing.restoreAllocator(rationed);
	assert(!joined("").isNull, "joining nothing needs no allocation");
	assert(joined("").get.isNull, "joining nothing gives the empty string");

	String nothing;
	auto withNull = joined("a", nothing, "b").get;
	scope(exit) free(withNull);
	assert(slice(withNull) == "ab", "an empty String piece appends nothing");

	auto world = clone("World").get;
	scope(exit) free(world);
	auto mixed = joined("Hello, ".ptr, world, "!".ptr).get;
	scope(exit) free(mixed);
	assert(equal(mixed, "Hello, World!"), "C strings and Strings join");

	auto formatted = format("%s %s%c\n", "Hello".ptr, "World".ptr, '!').get;
	scope(exit) free(formatted);
	assert(equal(formatted, "Hello World!\n"), "format passes C strings and characters through");

	char[5] worldBuffer = "World";
	auto formattedSlices = format("%s %s%c%s%s", "Hello", worldBuffer[], '!', "", world).get;
	scope(exit) free(formattedSlices);
	assert(equal(formattedSlices, "Hello World!World"), "slices and Strings stand in for %s");
	assert(format("%s", "").get.isNull, "formatting to nothing gives the empty string");
	assert(format("").get.isNull, "an empty format gives the empty string");

	const size_t constNumber = 7;
	immutable(char)* immutablePointer = "imm".ptr;
	const char* constPointer = "c".ptr;
	auto formattedQualified = format("%03zu %s %s", constNumber, immutablePointer, constPointer).get;
	scope(exit) free(formattedQualified);
	assert(equal(formattedQualified, "007 imm c"), "qualified arguments pass through");
}

@system unittest {
	fp.pointer.Allocator previous;
	foreach (allowed; 0 .. 2) {
		previous = fp.testing.limitAllocations(allowed);
		assert(format("%s", "text").isNull, "format is refused when its copy or result is refused");
		fp.testing.restoreAllocator(previous);
	}

	String text;
	previous = fp.testing.limitAllocations();
	assert(!append(text, 'a'), "appending to the empty string is refused");
	fp.testing.restoreAllocator(previous);
	assert(text.isNull, "a refused append leaves the empty string null");

	assert(append(text, 'a'), "appending a character succeeds");
	scope(exit) free(text);
	while (size(text) < fp.dynarray.capacity(fp.dynarray.DynamicArray!char(text.ptr)))
		assert(append(text, 'a'), "appending within capacity succeeds");
	immutable filled = size(text);
	previous = fp.testing.limitAllocations();
	assert(!append(text, 'b'), "appending past capacity is refused");
	fp.testing.restoreAllocator(previous);
	assert(size(text) == filled, "a refused append leaves the size alone");
	assert(text.ptr[filled] == '\0', "a refused append leaves the terminator in place");

	auto single = clone("x").get;
	scope(exit) free(single);
	previous = fp.testing.limitAllocations();
	assert(!append(s, "more", '1'));
	fp.testing.restoreAllocator(previous);
	assert(equal(single, "x"), "a refused append leaves the text alone");

	previous = fp.testing.limitAllocations(1);
	assert(!append(single, "abc", "a piece longer than the first allocation"), "an append refused at its second piece fails");
	fp.testing.restoreAllocator(previous);
	assert(equal(single, "x"), "an append refused partway undoes its first piece");
	assert(single.ptr[1] == '\0', "an append refused partway restores the terminator");

	previous = fp.testing.limitAllocations(1);
	assert(joined("abc", "a piece longer than the first allocation").isNull, "a join refused partway gives null");
	fp.testing.restoreAllocator(previous);
}

@system unittest {
	String nothing;
	assert(repeat(nothing, 0), "repeating the empty string 0 times succeeds");
	assert(nothing.isNull, "repeating nothing 0 times leaves it null");
	assert(repeat(nothing, 3), "repeating the empty string succeeds");
	assert(nothing.isNull, "repeating nothing allocates nothing");

	auto replaced = clone("Hello World").get;
	scope(exit) free(replaced);
	assert(repeat(replaced, 5), "repeating a short text succeeds");
	assert(equal(replaced, "Hello WorldHello WorldHello WorldHello WorldHello World"), "repeat writes every copy");
	assert(replaced.ptr[55] == '\0', "a repeated text is NUL-terminated");
	assert(!repeat(replaced, size_t.max / 5 + 1), "a repetition whose size wraps is refused");
	assert(size(replaced) == 55, "a refused repeat leaves the text alone");

	auto emptied = clone("ab").get;
	scope(exit) free(emptied);
	assert(replaceRange(emptied, 0, 2, ""), "replacing everything with nothing succeeds");
	assert(repeat(emptied, 3), "repeating an emptied string succeeds");
	assert(size(emptied) == 0, "repeating an emptied string keeps it empty");

	assert(replaceAll(replaced, "World", "Bob"), "replacing with a shorter text succeeds");
	assert(equal(replaced, "Hello BobHello BobHello BobHello BobHello Bob"), "every match was replaced");
	assert(replaceAll(replaced, "Bob", "World!"), "replacing with a longer text succeeds");
	assert(equal(replaced, "Hello World!Hello World!Hello World!Hello World!Hello World!"), "every match was replaced");
	assert(replaceAll(replaced, "World!", "Earth!", 12), "replacing from an offset succeeds");
	assert(equal(replaced, "Hello World!Hello Earth!Hello Earth!Hello Earth!Hello Earth!"), "matches before start are kept");
	assert(replaceAll(replaced, "absent", "x"), "replacing an absent pattern succeeds");
	assert(size(replaced) == 60, "replacing an absent pattern changes nothing");

	auto gone = clone("aaa").get;
	assert(replaceAll(gone, 'a', ""), "deleting every character succeeds");
	assert(gone.isNull, "deleting everything frees the text");

	auto replacedRange = clone("Hello World").get;
	scope(exit) free(replacedRange);
	assert(replaceRange(replacedRange, 6, 5, "Bob"), "replacing a range succeeds");
	assert(equal(replacedRange, "Hello Bob"), "the range was replaced");
	assert(replaceRange(replacedRange, 0, 0, ">"), "inserting at the start succeeds");
	assert(replaceRange(replacedRange, size(replacedRange), 0, "<"), "inserting at the end succeeds");
	assert(equal(replacedRange, ">Hello Bob<"), "zero-length ranges insert");

	auto replacedFirst = clone("Hello World World").get;
	scope(exit) free(replacedFirst);
	assert(replaceFirst(replacedFirst, "World", "Bob") == 6, "string operation produced expected result");
	assert(equal(replacedFirst, "Hello Bob World"), "string operation produced expected result");
	assert(replaceFirst(replacedFirst, "World", "Bob", 7) == 10, "string operation produced expected result");
	assert(equal(replacedFirst, "Hello Bob Bob"), "string operation produced expected result");

	auto s = clone("one two one").get;
	scope(exit) free(s);
	assert(replaceFirst(s, "two".ptr, s[4 .. 7]) == 4, "string operation produced expected result");
	assert(equal(s, "one two one"), "string comparison matches expected");
}

@system unittest {
	auto previous = fp.dynarray.beginPoisoningAllocator();
	scope(exit) fp.dynarray.endPoisoningAllocator(previous);

	auto s = clone("abcd").get;
	scope(exit) free(s);
	assert(size(s) == fp.dynarray.capacity(fp.dynarray.DynamicArray!char(s.ptr)), "size or length matches expected");
	auto twice = joined(s, s).get;
	scope(exit) free(twice);
	assert(concatenate(s, s));
	assert(equal(s, twice));
	assert(append(s, s[0 .. 2], '1'));
	assert(startsWith(s, twice) && endsWith(s, "ab1"));

	auto r = clone("abcdef").get;
	scope(exit) free(r);
	assert(replaceRange(r, 2, 2, r[1 .. 5]), "string transformation matches expected output");
	assert(equal(r, "abbcdeef"), "string comparison matches expected");
	assert(replaceRange(r, 0, 4, r[5 .. 6]), "string transformation matches expected output");
	assert(equal(r, "edeef"), "string comparison matches expected");
	assert(replaceRange(r, 0, 2, r[2 .. 4]), "string transformation matches expected output");
	assert(equal(r, "eeeef"), "string comparison matches expected");

	auto t = clone("a-b-c").get;
	scope(exit) free(t);
	assert(replaceAll(t, t[1 .. 2], "+"), "string operation produced expected result");
	assert(equal(t, "a+b+c"), "string comparison matches expected");
	assert(replaceAll(t, "+", t), "string operation produced expected result");
	assert(equal(t, "aa+b+cba+b+cc"), "string comparison matches expected");

	auto u = clone("abcd").get;
	scope(exit) free(u);
	assert(append(u, "x", u, u[1 .. 2]), "string operation produced expected result");
	assert(equal(u, "abcdxabcdb"), "string comparison matches expected");
}

@system unittest {
	auto ab = clone("ab").get;
	scope(exit) free(ab);
	auto previous = fp.testing.limitAllocations(0);
	assert(!repeat(ab, 3), "repeating is refused with no allocation allowed");
	fp.testing.restoreAllocator(previous);
	assert(equal(ab, "ab"), "a refused repeat leaves the text alone");
	assert(ab.ptr[2] == '\0', "a refused repeat leaves the terminator alone");

	auto dash = clone("a-b").get;
	scope(exit) free(dash);
	previous = fp.testing.limitAllocations();
	assert(replaceFirst(dash, "-", "--") == fp.pointer.allocationRefused, "a growing replaceFirst is refused");
	assert(!replaceAll(dash, "-", "--"), "a growing replaceAll is refused");
	assert(!replaceRange(dash, 0, 0, dash), "inserting a text into itself is refused");
	fp.testing.restoreAllocator(previous);
	assert(equal(dash, "a-b"), "refused edits leave the text alone");

	foreach (allowed; 0 .. 6) {
		auto many = clone("x-").get;
		scope(exit) free(many);
		assert(repeat(many, 32), "repeating a short text succeeds");
		assert(concatenate(many, "x"), "concatenating a character succeeds");
		auto original = clone(many).get;
		scope(exit) free(original);
		previous = fp.testing.limitAllocations(allowed);
		immutable done = replaceAll(many, "-", "<->");
		fp.testing.restoreAllocator(previous);
		if (!done) {
			assert(equal(many, original), "a refused replaceAll leaves the text alone");
			continue;
		}
		assert(size(many) == 65 + 2 * 32, "each of the 32 dashes grew by two bytes");
		assert(startsWith(many, "x<->x<->"), "the replacement starts the text");
		assert(endsWith(many, "x<->x"), "the replacement reaches the end");
	}
}

@system unittest {
	auto previous = fp.dynarray.beginPoisoningAllocator();
	scope(exit) fp.dynarray.endPoisoningAllocator(previous);

	auto letters = clone("abcd").get;
	scope(exit) free(letters);
	assert(size(letters) == fp.dynarray.capacity(fp.dynarray.DynamicArray!char(letters.ptr)), "a clone has no spare capacity");
	auto twice = joined(letters, letters).get;
	scope(exit) free(twice);
	assert(concatenate(letters, letters), "appending a text to itself succeeds");
	assert(equal(letters, twice), "a self-append reads the text before it moved");
	assert(append(letters, letters[0 .. 2], 1), "appending a view of the text succeeds");
	assert(startsWith(letters, twice), "the text before the append is kept");
	assert(endsWith(letters, "ab1"), "a viewing piece appends what it viewed");

	auto edited = clone("abcdef").get;
	scope(exit) free(edited);
	assert(replaceRange(edited, 2, 2, edited[1 .. 5]), "a growing replacement viewing the text succeeds");
	assert(equal(edited, "abbcdeef"), "the replacement copied what it viewed before the shift");
	assert(replaceRange(edited, 0, 4, edited[5 .. 6]), "a shrinking replacement viewing the text succeeds");
	assert(equal(edited, "edeef"), "the replacement moved before the removal");
	assert(replaceRange(edited, 0, 2, edited[2 .. 4]), "a same-size replacement viewing the text succeeds");
	assert(equal(edited, "eeeef"), "the replacement overwrote in place");

	auto dashed = clone("a-b-c").get;
	scope(exit) free(dashed);
	assert(replaceAll(dashed, dashed[1 .. 2], "+"), "a needle that views the text is replaced");
	assert(equal(dashed, "a+b+c"), "every match of the viewing needle was replaced");
	assert(replaceAll(dashed, "+", dashed), "the text itself can be the replacement");
	assert(equal(dashed, "aa+b+cba+b+cc"), "each match took the whole original text");

	auto pieces = clone("abcd").get;
	scope(exit) free(pieces);
	assert(append(pieces, "x", pieces, pieces[1 .. 2]), "several viewing pieces append");
	assert(equal(pieces, "abcdxabcdb"), "each viewing piece appends what it viewed before the first append");
}
