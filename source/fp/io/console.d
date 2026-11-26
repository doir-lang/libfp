/// Console output, abnormal process termination, and ANSI/UTF-8 console setup: `Console`, `print`, `abort`, and `enableAnsiColorsAndUTF8`.
///
/// Examples:
/// ---
/// assert(!print("fp.io.console: ", 3, '\n').isNull);
/// assert(!print(Console.error, "fp.io.console: to standard error\n").isNull);
/// ---
module fp.io.console;

static import fp.io.descriptor;
static import fp.string;
static import fp.string.numbers;
static import fp.string.utf;
static import std.typecons;


@nogc nothrow:


/// The descriptors every process starts with, on POSIX, Windows and WASI alike, to pass wherever a `Descriptor` is taken.
enum Console : fp.io.descriptor.Descriptor {
	input = fp.io.descriptor.Descriptor(0), /// Standard input.
	output = fp.io.descriptor.Descriptor(1), /// Standard output.
	error = fp.io.descriptor.Descriptor(2), /// Standard error.
}

/// Writes `values` to standard output, or to the descriptor a leading `Descriptor` names, as one `writeAll`: slices and fp strings as they are, characters as UTF-8, and numbers as `fp.string.append` writes them.
/// Nothing goes through C's buffered `stdout`, so text printed here is not reordered against later writes to the same descriptor.
///
/// Returns an empty `Nullable` if an allocation was refused, writing nothing, or the write failed, perhaps after part of the text was written.
///
/// Params:
///   values = Optional leading `Descriptor` followed by strings, chars, or numbers to print.
///
/// Returns: Number of bytes written, or an empty `Nullable` on allocation or write failure.
///
/// Examples:
/// ---
/// static import fp.io.descriptor;
/// assert(print("fp.io: ", 3, " values, ", 1.5, '\n').get == 21);
/// assert(!print(Console.error, "fp.io: to standard error\n").isNull);
/// assert(print(fp.io.descriptor.Descriptor.init, "no such descriptor").isNull);
/// ---
std.typecons.Nullable!size_t print(Values...)(Values values) {
	static if (Values.length > 0 && is(Values[0] : fp.io.descriptor.Descriptor)) {
		immutable fp.io.descriptor.Descriptor descriptor = values[0];
		alias pieces = values[1 .. $];
	} else {
		immutable fp.io.descriptor.Descriptor descriptor = Console.output;
		alias pieces = values;
	}
	fp.string.String text;
	scope(exit) fp.string.free(text);
	if (!fp.string.append(text, pieces) || !fp.io.descriptor.writeAll(descriptor, fp.string.slice(text)))
		return typeof(return).init;
	return typeof(return)(fp.string.size(text));
}

/// Writes `message` to standard error, then ends the process abnormally through C's `abort`, which raises `SIGABRT` where there are signals and traps on WASI.
/// Its pieces are slices, characters (`wchar` and `dchar` encoded as UTF-8, an unencodable one as U+FFFD) and integers (a `bool` as `1` or `0`), each written as it comes without allocating, so it can report a refused allocation; a write that fails is skipped.
/// It does not return.
///
/// Params:
///   Pieces = Types of the pieces.
///   message = Slices, characters, and integers written to stderr without allocating.
///
/// Returns: Never returns (aborts the process).
///
/// Examples:
/// ---
/// static void check(bool ok, long detail) @nogc nothrow {
/// 	if (!ok) abort("check failed: ", detail, '\n');
/// }
/// check(true, 0);
/// ---
noreturn abort(Pieces...)(Pieces message) @trusted {
	foreach (piece; message) {
		alias T = typeof(piece);
		static if (is(T : const(char)[])) {
			cast(void) fp.io.descriptor.writeAll(Console.error, piece);
		} else static if (is(immutable T == immutable char)) {
			cast(void) fp.io.descriptor.writeAll(Console.error, (&piece)[0 .. 1]);
		} else static if (is(immutable T == immutable wchar) || is(immutable T == immutable dchar)) {
			char[fp.string.utf.maxSequenceSize] buffer;
			auto encoded = fp.string.utf.encode(piece, buffer);
			if (encoded.size == 0) encoded = fp.string.utf.encode(fp.string.utf.replacementCharacter, buffer);
			cast(void) fp.io.descriptor.writeAll(Console.error, buffer[0 .. encoded.size]);
		} else static if (__traits(isUnsigned, T)) {
			char[fp.string.numbers.maxDecimalSize] buffer;
			cast(void) fp.io.descriptor.writeAll(Console.error, fp.string.numbers.formatUnsigned(piece, buffer));
		} else static if (__traits(isIntegral, T)) {
			char[fp.string.numbers.maxDecimalSize] buffer;
			cast(void) fp.io.descriptor.writeAll(Console.error, fp.string.numbers.formatSigned(piece, buffer));
		} else {
			static assert(0, "cannot write a " ~ T.stringof);
		}
	}
	static import core.stdc.stdlib;
	core.stdc.stdlib.abort();
}

/// Switches the Windows console to UTF-8 output and ANSI escape processing, so colored UTF-8 text such as rendered diagnostics prints as intended; terminals elsewhere already handle both, so there it does nothing.
///
/// Returns false on Windows if standard output is not a console, such as when it is redirected, or the console refused either setting.
///
/// Returns: True on non-Windows or if Windows console UTF-8 and ANSI mode were enabled.
///
/// Examples:
/// ---
/// cast(void) enableAnsiColorsAndUTF8();
/// ---
bool enableAnsiColorsAndUTF8() @trusted {
	version(Windows) {
		static import core.sys.windows.windows;
		if (!core.sys.windows.windows.SetConsoleOutputCP(core.sys.windows.windows.CP_UTF8)) return false;
		auto output = core.sys.windows.windows.GetStdHandle(core.sys.windows.windows.STD_OUTPUT_HANDLE);
		core.sys.windows.windows.DWORD mode = 0;
		if (output == core.sys.windows.windows.INVALID_HANDLE_VALUE) return false;
		if (!core.sys.windows.windows.GetConsoleMode(output, &mode)) return false;
		return core.sys.windows.windows.SetConsoleMode(output, mode | core.sys.windows.windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING) != 0;
	} else {
		return true;
	}
}


// --- tests -------------------------------------------------------------------

@system unittest {
	static import fp.io.file;
	static import fp.testing;

	auto scratch = fp.testing.openScratchFile();
	assert(!scratch.isNull, "a scratch file opens");
	scope(exit) fp.testing.free(scratch.get);
	immutable printed = print(scratch.get.descriptor, "hello ", 42, ' ', '€', 1.5);
	assert(!printed.isNull, "printing to a file succeeds");
	assert(printed.get == "hello 42 €1.5".length, "print reports the byte count written");
	auto written = fp.io.file.readFile(fp.string.slice(scratch.get.path));
	assert(!written.isNull, "the scratch file reads back");
	assert(fp.string.equal(written.get, "hello 42 €1.5"), "print writes every piece as text");
	fp.string.free(written.get);

	const previous = fp.testing.limitAllocations(0);
	immutable refusedPrint = print(scratch.get.descriptor, "lost").isNull;
	fp.testing.restoreAllocator(previous);
	assert(refusedPrint, "print fails when its text cannot be built");
	assert(print(fp.io.descriptor.Descriptor.init, "x").isNull, "print fails on a descriptor that is not open");
	immutable emptyPrint = print();
	assert(!emptyPrint.isNull, "printing nothing succeeds");
	assert(emptyPrint.get == 0, "printing nothing writes zero bytes");
	immutable emptyNamed = print(Console.output);
	assert(!emptyNamed.isNull, "printing nothing to a named descriptor succeeds");
	assert(emptyNamed.get == 0, "printing nothing to a named descriptor writes zero bytes");

	// `abort` writes every piece to standard error before it ends with `SIGABRT`, so point standard error at a scratch file while it runs.
	version(Posix) static if (fp.testing.catchesAborts) {
		static import core.sys.posix.unistd;
		auto abortScratch = fp.testing.openScratchFile();
		assert(!abortScratch.isNull, "handle is non-null as expected");
		scope(exit) fp.testing.free(abortScratch.get);
		immutable savedError = core.sys.posix.unistd.dup(Console.error.raw);
		assert(savedError >= 0 && core.sys.posix.unistd.dup2(abortScratch.get.descriptor.raw, Console.error.raw) == Console.error.raw);
		immutable aborted = fp.testing.aborts(() { abort("fp.io: ", -5, ' ', 7u, '\n'); });
		assert(core.sys.posix.unistd.dup2(savedError, Console.error.raw) == Console.error.raw && core.sys.posix.unistd.close(savedError) == 0);
		assert(aborted);
		auto reported = fp.io.file.readFile(fp.string.slice(abortScratch.get.path));
		assert(!reported.isNull && fp.string.equal(reported.get, "fp.io: -5 7\n"), "string comparison matches expected");
		fp.string.free(reported.get);
	}

	// Terminals other than Windows' console already take UTF-8 and ANSI escapes; whether a Windows test run has a console varies.
	version(Windows) {
		cast(void) enableAnsiColorsAndUTF8();
	} else {
		assert(enableAnsiColorsAndUTF8(), "setup does nothing and succeeds outside Windows");
	}
}
