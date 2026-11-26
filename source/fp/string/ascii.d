/// ASCII character classes and case: digits, letters, whitespace, and comparison that folds ASCII letters to one case.
/// A byte outside ASCII belongs to no class and is never changed, so all of these are safe on UTF-8 text.
///
/// Examples:
/// ---
/// assert('7'.isDigit);
/// assert('q'.isLetter);
/// assert('\t'.isWhitespace);
/// assert('a'.toUpper == 'A');
/// assert('1'.toUpper == '1');
/// assert(equalIgnoringCase("Content-Length", "content-length"));
/// ---
module fp.string.ascii;

static import fp.pointer;
static import fp.string;


@nogc nothrow:


// --- classes -----------------------------------------------------------------

/// The ASCII whitespace characters `isWhitespace` accepts, as the default set `fp.string.trim` and its kin remove.
///
/// Examples:
/// ---
/// foreach (character; whitespace)
/// 	assert(character.isWhitespace);
/// ---
enum string whitespace = " \t\n\v\f\r";

/// The bit that tells an ASCII letter's lowercase form (set) from its uppercase form (clear).
///
/// Examples:
/// ---
/// assert(('A' | caseBit) == 'a');
/// assert(('a' & ~caseBit) == 'A');
/// ---
enum char caseBit = 0x20;

/// Whether `character` is an ASCII decimal digit.
///
/// Params:
///   character = Byte to classify.
///
/// Returns: True if `character` is in `'0' .. '9'`.
///
/// Examples:
/// ---
/// assert('7'.isDigit);
/// assert(!'a'.isDigit);
/// ---
bool isDigit(char character) { return character >= '0' && character <= '9'; }

/// Whether `character` is an ASCII octal digit.
///
/// Params:
///   character = Byte to classify.
///
/// Returns: True if `character` is in `'0' .. '7'`.
///
/// Examples:
/// ---
/// assert('7'.isOctalDigit);
/// assert(!'8'.isOctalDigit);
/// ---
bool isOctalDigit(char character) { return character >= '0' && character <= '7'; }

/// Whether `character` is an ASCII hexadecimal digit, in either case.
///
/// Params:
///   character = Byte to classify.
///
/// Returns: True if `character` is an ASCII hexadecimal digit.
///
/// Examples:
/// ---
/// assert('f'.isHexDigit);
/// assert('F'.isHexDigit);
/// assert(!'g'.isHexDigit);
/// ---
bool isHexDigit(char character) {
	immutable lowered = toLower(character);
	return isDigit(character) || (lowered >= 'a' && lowered <= 'f');
}

/// Whether `character` is an ASCII uppercase letter.
///
/// Params:
///   character = Byte to classify.
///
/// Returns: True if `character` is in `'A' .. 'Z'`.
///
/// Examples:
/// ---
/// assert('Q'.isUpper);
/// assert(!'q'.isUpper);
/// assert(!'1'.isUpper);
/// ---
bool isUpper(char character) { return character >= 'A' && character <= 'Z'; }

/// Whether `character` is an ASCII lowercase letter.
///
/// Params:
///   character = Byte to classify.
///
/// Returns: True if `character` is in `'a' .. 'z'`.
///
/// Examples:
/// ---
/// assert('q'.isLower);
/// assert(!'Q'.isLower);
/// assert(!'1'.isLower);
/// ---
bool isLower(char character) { return character >= 'a' && character <= 'z'; }

/// Whether `character` is an ASCII letter, in either case.
///
/// Params:
///   character = Byte to classify.
///
/// Returns: True if `character` is an ASCII letter.
///
/// Examples:
/// ---
/// assert('q'.isLetter);
/// assert('Q'.isLetter);
/// assert(!'1'.isLetter);
/// ---
bool isLetter(char character) { return isUpper(character) || isLower(character); }

/// Whether `character` is an ASCII letter or decimal digit.
///
/// Params:
///   character = Byte to classify.
///
/// Returns: True if `character` is an ASCII letter or decimal digit.
///
/// Examples:
/// ---
/// assert('q'.isAlphanumeric);
/// assert('7'.isAlphanumeric);
/// assert(!'_'.isAlphanumeric);
/// ---
bool isAlphanumeric(char character) { return isLetter(character) || isDigit(character); }

/// Whether `character` is ASCII whitespace: a space, tab, line feed, vertical tab, form feed or carriage return.
///
/// Params:
///   character = Byte to classify.
///
/// Returns: True if `character` is ASCII whitespace.
///
/// Examples:
/// ---
/// assert(' '.isWhitespace);
/// assert('\r'.isWhitespace);
/// assert(!'x'.isWhitespace);
/// assert(!'\0'.isWhitespace);
/// ---
bool isWhitespace(char character) { return character == ' ' || (character >= '\t' && character <= '\r'); }


// --- case --------------------------------------------------------------------

/// `character` with an ASCII uppercase letter lowered; any other byte as it is.
///
/// Params:
///   character = Byte to lower.
///
/// Returns: Lowercase equivalent of `character` if uppercase ASCII, otherwise `character`.
///
/// Examples:
/// ---
/// assert('Q'.toLower == 'q');
/// assert('q'.toLower == 'q');
/// assert('['.toLower == '[');
/// ---
char toLower(char character) { return isUpper(character) ? cast(char)(character | caseBit) : character; }

/// `character` with an ASCII lowercase letter raised; any other byte as it is.
///
/// Params:
///   character = Byte to raise.
///
/// Returns: Uppercase equivalent of `character` if lowercase ASCII, otherwise `character`.
///
/// Examples:
/// ---
/// assert('q'.toUpper == 'Q');
/// assert('Q'.toUpper == 'Q');
/// assert('{'.toUpper == '{');
/// ---
char toUpper(char character) { return isLower(character) ? cast(char)(character & ~caseBit) : character; }

/// Lowers every ASCII uppercase letter of `text` in place.
/// It cannot fail.
///
/// Params:
///   text = Mutable character slice lowercased in place.
///
/// Examples:
/// ---
/// char[5] text = "MiXeD";
/// text[].lowerInPlace();
/// assert(text == "mixed");
/// ---
void lowerInPlace(char[] text) {
	foreach (ref character; text)
		character = toLower(character);

	foreach (character; text)
		assert(!isUpper(character), "no uppercase letter is left");
}

/// Raises every ASCII lowercase letter of `text` in place.
/// It cannot fail.
///
/// Params:
///   text = Mutable character slice uppercased in place.
///
/// Examples:
/// ---
/// char[5] text = "MiXeD";
/// text[].upperInPlace();
/// assert(text == "MIXED");
/// ---
void upperInPlace(char[] text) {
	foreach (ref character; text)
		character = toUpper(character);

	foreach (character; text)
		assert(!isLower(character), "no lowercase letter is left");
}


// --- comparison --------------------------------------------------------------

/// Whether `first` and `second` hold the same characters once ASCII letters are folded to one case; other bytes must match exactly.
///
/// Params:
///   A = String-like type of `first`.
///   B = String-like type of `second`.
///   first = First string-like value to compare.
///   second = Second string-like value to compare.
///
/// Returns: True if `first` and `second` match with ASCII case folded.
///
/// Examples:
/// ---
/// assert(equalIgnoringCase("Content-Length", "content-length"));
/// assert(!equalIgnoringCase("abc", "abd"));
/// assert(!equalIgnoringCase("a", "ab"));
/// ---
bool equalIgnoringCase(A, B)(A first, B second) if (fp.string.isStringLike!A && fp.string.isStringLike!B) {
	const(char)[] ours = fp.string.slice(first);
	const(char)[] theirs = fp.string.slice(second);
	return ours.length == theirs.length && sameIgnoringCase(ours, theirs);
}

/// Whether `needle` occurs in `haystack` starting exactly at `start` (0 by default), ASCII letters folded to one case.
///
/// Params:
///   H = String-like type of `haystack`.
///   N = String-like type of `needle`.
///   haystack = Sequence to search in.
///   needle = Pattern to search for.
///   start = Byte offset in `haystack` at which to check for `needle`.
///
/// Returns: True if `haystack[start .. $]` starts with `needle` ignoring ASCII case.
///
/// Examples:
/// ---
/// assert("Content-Type: text".startsWithIgnoringCase("content-type"));
/// assert("x-API-Key".startsWithIgnoringCase("api", 2));
/// assert(!"ab".startsWithIgnoringCase("abc"));
/// ---
bool startsWithIgnoringCase(H, N)(H haystack, N needle, size_t start = 0) if (fp.string.isStringLike!H && fp.string.isStringLike!N) {
	const(char)[] text = fp.string.slice(haystack);
	const(char)[] pattern = fp.string.slice(needle);
	if (start > text.length || pattern.length > text.length - start) return false;
	return sameIgnoringCase(text[start .. start + pattern.length], pattern);
}

/// Whether `haystack` ends with `needle`, ASCII letters folded to one case.
///
/// Params:
///   H = String-like type of `haystack`.
///   N = String-like type of `needle`.
///   haystack = Sequence to test.
///   needle = Suffix to match.
///
/// Returns: True if `haystack` ends with `needle` ignoring ASCII case.
///
/// Examples:
/// ---
/// assert("archive.TAR.GZ".endsWithIgnoringCase(".tar.gz"));
/// assert(!"ab".endsWithIgnoringCase("abc"));
/// ---
bool endsWithIgnoringCase(H, N)(H haystack, N needle) if (fp.string.isStringLike!H && fp.string.isStringLike!N) {
	const(char)[] text = fp.string.slice(haystack);
	const(char)[] pattern = fp.string.slice(needle);
	if (pattern.length > text.length) return false;
	return sameIgnoringCase(text[$ - pattern.length .. $], pattern);
}

// wrapper: container vocabulary every reader knows
/// Whether `needle` occurs anywhere in `haystack` at or after `start` (0 by default), ASCII letters folded to one case.
///
/// Params:
///   H = String-like type of `haystack`.
///   N = String-like type of `needle`.
///   haystack = Sequence to search in.
///   needle = Pattern to search for.
///   start = Byte offset in `haystack` from which to start searching.
///
/// Returns: True if `needle` appears in `haystack[start .. $]` ignoring ASCII case.
///
/// Examples:
/// ---
/// assert("Transfer-Encoding: Chunked".containsIgnoringCase("CHUNKED"));
/// assert(!"abc".containsIgnoringCase("x"));
/// ---
bool containsIgnoringCase(H, N)(H haystack, N needle, size_t start = 0) if (fp.string.isStringLike!H && fp.string.isStringLike!N) {
	return findIgnoringCase(haystack, needle, start) != fp.pointer.notFound;
}

/// The index of the first `needle` in `haystack` at or after `start` (0 by default), ASCII letters folded to one case, or `fp.pointer.notFound`.
///
/// Params:
///   H = String-like type of `haystack`.
///   N = String-like type of `needle`.
///   haystack = Sequence to search in.
///   needle = Pattern to search for.
///   start = Byte offset in `haystack` from which to start searching.
///
/// Returns: Byte index of the first case-insensitive match, or `fp.pointer.notFound`.
///
/// Examples:
/// ---
/// static import fp.pointer;
/// assert("Transfer-Encoding: Chunked".findIgnoringCase("CHUNKED") == 19);
/// assert("abc".findIgnoringCase("x") == fp.pointer.notFound);
/// ---
size_t findIgnoringCase(H, N)(H haystack, N needle, size_t start = 0) if (fp.string.isStringLike!H && fp.string.isStringLike!N) {
	const(char)[] text = fp.string.slice(haystack);
	const(char)[] pattern = fp.string.slice(needle);
	if (start > text.length || pattern.length > text.length - start) return fp.pointer.notFound;

	foreach (at; start .. text.length - pattern.length + 1)
		if (sameIgnoringCase(text[at .. at + pattern.length], pattern)) return at;
	return fp.pointer.notFound;
}


// --- helpers -----------------------------------------------------------------

private bool sameIgnoringCase(const(char)[] first, const(char)[] second) {
	assert(first.length == second.length, "only texts of one length are compared");

	foreach (i; 0 .. first.length)
		if (toLower(first[i]) != toLower(second[i])) return false;
	return true;
}


// --- tests -------------------------------------------------------------------

@system unittest {
	assert(isDigit('0'), "0 is a digit");
	assert(isDigit('9'), "9 is a digit");
	assert(!isDigit('a'), "a letter is not a digit");
	assert(!isDigit('/'), "the byte before 0 is not a digit");
	assert(isOctalDigit('0'), "0 is an octal digit");
	assert(isOctalDigit('7'), "7 is an octal digit");
	assert(!isOctalDigit('8'), "8 is not an octal digit");
	assert(isHexDigit('0'), "0 is a hex digit");
	assert(isHexDigit('f'), "f is a hex digit");
	assert(isHexDigit('F'), "F is a hex digit");
	assert(!isHexDigit('g'), "g is not a hex digit");
	assert(!isHexDigit('G'), "G is not a hex digit");
	assert(isLetter('a'), "a is a letter");
	assert(isLetter('Z'), "Z is a letter");
	assert(!isLetter('0'), "a digit is not a letter");
	assert(!isLetter('@'), "the byte before A is not a letter");
	assert(!isLetter('['), "the byte after Z is not a letter");
	foreach (character; whitespace)
		assert(isWhitespace(character), "every whitespace character is whitespace");
	foreach (i; 0 .. 256) {
		immutable character = cast(char) i;
		assert(isAlphanumeric(character) == (isLetter(character) || isDigit(character)), "alphanumeric means letter or digit");
		if (i < 0x80) continue;
		assert(!isDigit(character), "a non-ASCII byte is no digit");
		assert(!isHexDigit(character), "a non-ASCII byte is no hex digit");
		assert(!isLetter(character), "a non-ASCII byte is no letter");
		assert(!isWhitespace(character), "a non-ASCII byte is no whitespace");
	}
}

@system unittest {
	foreach (i; 0 .. 256) {
		immutable character = cast(char) i;
		if (!isLetter(character)) {
			assert(toLower(character) == character, "lowering leaves a non-letter alone");
			assert(toUpper(character) == character, "raising leaves a non-letter alone");
			continue;
		}
		assert(toLower(character) == (character | caseBit), "lowering sets the case bit");
		assert(toUpper(character) == (character & ~caseBit), "raising clears the case bit");
	}
	char[6] mixed = "a\xC3\x84Z[@";
	lowerInPlace(mixed[]);
	assert(mixed == "a\xC3\x84z[@", "lowering changes only ASCII letters");
	upperInPlace(mixed[]);
	assert(mixed == "A\xC3\x84Z[@", "raising changes only ASCII letters");

	assert(equalIgnoringCase("", ""), "empty texts are equal");
	assert(equalIgnoringCase("ÄbC", "Äbc"), "ASCII letters fold, other bytes match exactly");
	assert(!equalIgnoringCase("[", "{"), "[ and { differ only in the case bit, but are not letters");
	assert(!equalIgnoringCase("@", "`"), "@ and ` differ only in the case bit, but are not letters");
	assert(equalIgnoringCase(null, ""), "null equals the empty text");
	assert(equalIgnoringCase("ABC".ptr, "abc"), "a C string compares by its text");
	assert(startsWithIgnoringCase("abc", "", 3), "the empty pattern starts at the end");
	assert(!startsWithIgnoringCase("abc", "", 4), "nothing starts past the end");
	assert(!startsWithIgnoringCase("abc", "", size_t.max), "nothing starts at size_t.max");
	assert(findIgnoringCase("aBcAbC", "abc", 1) == 3, "find skips matches before start");
	assert(findIgnoringCase("abc", "", 3) == 3, "the empty pattern is found at the end");
	assert(findIgnoringCase("abc", "", 4) == fp.pointer.notFound, "a start past the end finds nothing");
	assert(findIgnoringCase("ab", "abc") == fp.pointer.notFound, "a longer pattern is not found");
	assert(findIgnoringCase("abcab", "ABD") == fp.pointer.notFound, "an absent pattern is not found");
}
