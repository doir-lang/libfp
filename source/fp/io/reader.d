/// Buffered descriptor reading and interactive terminal line editing: `Reader`, `Split`, `History`, `free`, and `read`.
///
/// Examples:
/// ---
/// Reader reader;
/// assert(read(reader, Split.lines).isNull);
/// assert(reader.failed);
/// ---
module fp.io.reader;

static import fp.algorithms.search;
static import fp.dynarray;
import fp.dynarray : back, pushBack, removeAt, size;
static import fp.io.console;
static import fp.io.descriptor;
static import fp.string;
import fp.string : append, concatenate, replaceRange, size, slice;
static import fp.string.ascii;
import fp.string.ascii : isWhitespace;
static import fp.string.utf;
import fp.string.utf : codepointCount, isContinuation, sequenceSize;
static import std.typecons;

version(Windows) {} else static import core.sys.posix.unistd;

version(WASI) {} else version(Posix) {
	version = lineEditing;
} else version(Windows) {
	version = lineEditing;
}

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// How many bytes a `Reader` reads at a time.
///
/// Examples:
/// ---
/// Reader reader;
/// assert(reader.buffer.length == readerBufferSize);
/// ---
enum size_t readerBufferSize = 1024;

/// The longest line, word or token `read` returns; a longer one fails the read rather than growing without bound.
///
/// Examples:
/// ---
/// static assert(maxPieceBytes >= readerBufferSize);
/// ---
enum size_t maxPieceBytes = size_t(1) << 24;

/// Buffered reader that reads lines, words, or delimiter-separated tokens from a file descriptor via `read` (with interactive line editing when reading from a terminal).
/// Because it buffers ahead, do not read from `descriptor` directly once you start calling `read`.
/// Initialize `descriptor` (and optionally `echo` for terminal editing) and leave the remaining fields default-initialized.
struct Reader {
	fp.io.descriptor.Descriptor descriptor; /// What it reads.
	fp.io.descriptor.Descriptor echo = fp.io.console.Console.output; /// Where a line being edited at a terminal is shown, which must be a terminal too for `read` to edit.
	bool failed; /// Whether a read failed or an allocation was refused, rather than the input ending, when `read` last returned null.
	/// Read-ahead byte buffer.
	char[readerBufferSize] buffer;
	/// Start offset of buffered unread bytes in `buffer`.
	size_t start;
	/// End offset of buffered unread bytes in `buffer`.
	size_t end;
	/// Whether the previous line or word ended at `\r` so a following `\n` completes the break.
	bool afterCarriageReturn;
	/// Whether EOF has been reached on the underlying descriptor.
	bool ended;
}

/// How `read` splits its input.
enum Split {
	/// At each line break, as `fp.string.breaksLine` says: `\n`, `\r\n` or a lone `\r`.
	/// An empty line is a line.
	lines,
	words, /// At runs of ASCII whitespace (`fp.string.ascii.isWhitespace`), which are skipped, so a word is never empty.
	tokens, /// At each byte of the delimiters `read` is given, each ending one token, so two in a row end an empty one.
}

/// What reads given it have returned, a copy of each, oldest first, keeping at most `limit` of the latest when `limit` is not 0, as a shell keeps its history.
/// Release it with `free`.
struct History {
	fp.dynarray.DynamicArray!(fp.string.String) entries; /// Recorded entries; an empty entry is an empty `String`.
	size_t limit; /// The most entries kept; 0 keeps every one.
}


// --- reading -----------------------------------------------------------------

/// The next line, word or token `reader` reads, as `split` says, without what ended it, as a new fp string the caller frees; an empty one is a null string.
/// `delimiters` are the bytes that end a token, and are given only for `Split.tokens`.
/// If `history` is given, a copy of what is returned is recorded in it.
///
/// A line ends at a lone `\r` without waiting to see whether a `\n` follows, so a terminal that sends `\r` for Enter is answered at once; a `\n` that does follow is skipped by the next read.
/// The input's last line, word or token needs nothing after it.
///
/// Reading lines with a `history` from a terminal, when `reader.echo` is one too, edits each line in place, as a shell does: Up and Down recall the history, Down past its newest entry returning to what was being typed; Left, Right, Home and End (or Ctrl-A and Ctrl-E) move by whole UTF-8 characters; Backspace and Delete remove one; Enter ends the line; and Ctrl-D on an empty line ends the input.
/// Ctrl-C restores the terminal and raises `SIGINT`; if that returns, the line is abandoned as a failed read.
/// On WASI, which has no terminal control, lines are read as from any descriptor.
///
/// Returns null once the input has ended.
/// Returns null with `reader.failed` set if a read failed, an allocation was refused, for the piece or for its copy in `history`, or the piece ran past `maxPieceBytes`; that piece is then lost, and `history` is as it was.
///
/// Params:
///   reader = Buffered input reader to consume from.
///   split = Delimiting strategy (`lines`, `words`, or `tokens`).
///   history = Optional interactive line-editing history (used for terminal `Split.lines`).
///   delimiters = Delimiter bytes when `split == Split.tokens`.
///
/// Returns: Next token/line as a `String`, or an empty `Nullable` on end of input, I/O error, or allocation refusal.
///
/// Examples:
/// ---
/// Reader reader;
/// assert(read(reader, Split.lines).isNull);
/// assert(reader.failed);
/// History history;
/// scope(exit) free(history);
/// assert(read(reader, Split.tokens, &history, ",;").isNull);
/// assert(history.entries.isNull);
/// ---
std.typecons.Nullable!(fp.string.String) read(ref Reader reader, Split split, History* history = null, const(char)[] delimiters = null) {
	assert(validateInvariants(reader), "read needs a valid reader");
	assert(history is null || validateInvariants(*history), "read needs a valid history");
	assert(split == Split.tokens || delimiters.size == 0, "delimiters are only allowed with Split.tokens");

	reader.failed = false;
	// A descriptor that is not a terminal cannot be made raw, so it is read as any other.
	version(lineEditing) {
		if (split == Split.lines && history !is null && isTerminal(reader.echo)) {
			auto saved = enterRawMode(reader.descriptor);
			if (!saved.isNull) return editAndRecord(reader, *history, saved.get);
		}
	}
	fp.string.String piece;
	immutable started = gather(reader, split, delimiters, piece);
	immutable kept = !reader.failed && started && (history is null || record(*history, piece.slice));
	if (!kept) {
		reader.failed = reader.failed || started;
		fp.string.free(piece);
	}

	assert(validateInvariants(reader), "read leaves the reader valid");
	assert(kept || piece.isNull, "a piece not returned was freed");
	return kept ? typeof(return)(piece) : typeof(return).init;
}

// wrapper: names `free` for a history, which owns only its entries
/// Releases every entry of `history`, leaving it empty with its `limit`.
///
/// Params:
///   history = Line-editing history whose entries are freed.
///
/// Examples:
/// ---
/// History history;
/// free(history);
/// assert(history.entries.isNull);
/// ---
void free(ref History history) {
	assert(validateInvariants(history), "free needs a valid history");

	fp.dynarray.free(history.entries);

	assert(validateInvariants(history), "free leaves the history valid");
}

/// Whether `reader`'s buffer cursor offsets are within bounds (`start <= end <= buffer.length`).
///
/// Params:
///   reader = Reader to validate.
///
/// Returns: True if all reader buffer invariants hold.
///
/// Examples:
/// ---
/// Reader reader;
/// assert(validateInvariants(reader));
/// ---
bool validateInvariants(const ref Reader reader) {
	return reader.end <= reader.buffer.length && reader.start <= reader.end;
}

/// Whether `history` holds a valid array of valid strings within its `limit`.
///
/// Params:
///   history = History to validate.
///
/// Returns: True if all history array, entry, and limit invariants hold.
///
/// Examples:
/// ---
/// History history;
/// assert(validateInvariants(history));
/// assert(validateInvariants(History.init));
/// ---
bool validateInvariants(const History history) @trusted {
	if (!fp.dynarray.validateInvariants(history.entries)) return false;
	if (history.limit != 0 && fp.dynarray.size(history.entries) > history.limit) return false;
	foreach (ref entry; fp.dynarray.slice(history.entries))
		if (!fp.string.validateInvariants(entry)) return false;
	return true;
}


// --- helpers -----------------------------------------------------------------

// Whether `character` ends a piece `split` splits off; `delimiters` end tokens.
private bool endsPiece(Split split, const(char)[] delimiters, char character) {
	assert(split == Split.tokens || delimiters.size == 0, "delimiters are only allowed with Split.tokens");

	final switch (split) {
		case Split.lines: return character == '\n' || character == '\r';
		case Split.words: return character.isWhitespace;
		case Split.tokens: return fp.algorithms.search.contains(delimiters, character);
	}
}

// Reads the next piece into `piece`, returning whether one started.
// A failed read, refusal or oversized piece sets `reader.failed`; the caller frees `piece`.
private bool gather(ref Reader reader, Split split, const(char)[] delimiters, ref fp.string.String piece) {
	bool started = false;
	while (!reader.ended || reader.start < reader.end) {
		if (reader.start == reader.end) {
			if (!refill(reader)) break;
			continue;
		}
		if (reader.afterCarriageReturn) {
			reader.afterCarriageReturn = false;
			if (reader.buffer[reader.start] == '\n') {
				++reader.start;
				continue;
			}
		}
		if (split == Split.words && !started && reader.buffer[reader.start].isWhitespace) {
			++reader.start;
			continue;
		}
		assert(reader.start < reader.end, "reader buffer has unread bytes");
		assert(reader.end <= reader.buffer.length, "reader end offset stays within buffer");
		const pending = reader.buffer[reader.start .. reader.end];
		size_t at = 0;
		while (at < pending.size && !endsPiece(split, delimiters, pending[at]))
			++at;
		if (piece.size + at > maxPieceBytes || !piece.concatenate(pending[0 .. at])) {
			reader.failed = true;
			break;
		}
		started = true;
		reader.start += at;
		if (at == pending.size) continue;
		reader.afterCarriageReturn = split != Split.tokens && pending[at] == '\r';
		++reader.start;
		break;
	}
	return started;
}

// Reads more into `reader`'s empty buffer; false, setting `reader.failed`, if the read failed.
private bool refill(ref Reader reader) {
	assert(reader.start == reader.end, "only an empty buffer is refilled");

	immutable got = fp.io.descriptor.readSome(reader.descriptor, reader.buffer[]);
	if (got < 0) {
		reader.failed = true;
		return false;
	}
	reader.ended = got == 0;
	reader.start = 0;
	reader.end = got;
	return true;
}

// Appends a copy of `piece` to `history`, dropping the oldest entry past its limit.
// False, leaving it as it was, if an allocation was refused.
private bool record(ref History history, const(char)[] piece) {
	assert(history.limit == 0 || history.entries.size <= history.limit, "history size stays within configured limit");

	std.typecons.Nullable!(fp.string.String) copy;
	copy = fp.string.clone(piece);
	if (copy.isNull || !history.entries.pushBack(copy.get)) return false;
	if (history.limit != 0 && history.entries.size > history.limit)
		cast(void) history.entries.removeAt(0);

	assert(history.limit == 0 || history.entries.size <= history.limit, "history size stays within configured limit");
	assert((*history.entries.back).slice == piece, "the newest entry is the piece recorded");
	return true;
}

version(lineEditing) {
	// What `nextByte` returns in place of a byte.
	private enum int endOfInput = -1;
	private enum int readFailed = -2;

	// Keys a terminal sends as single bytes.
	private enum int keyCtrlA = 0x01;
	private enum int keyCtrlC = 0x03;
	private enum int keyCtrlD = 0x04;
	private enum int keyCtrlE = 0x05;
	private enum int keyBackspace = 0x7F;
	private enum int keyCtrlH = 0x08;
	private enum int keyEscape = 0x1B;
	// The first byte that is typed text rather than a control key.
	private enum int firstPrintable = 0x20;

	// The final bytes of the control sequences for the arrows, Home, End and the numbered keys (`ESC [ n ~`).
	private enum int finalUp = 'A';
	private enum int finalDown = 'B';
	private enum int finalRight = 'C';
	private enum int finalLeft = 'D';
	private enum int finalHome = 'H';
	private enum int finalEnd = 'F';
	private enum int finalNumbered = '~';
	// The numbered keys' parameters: Home and End each have two, from different terminals.
	private enum int numberedHome = 1;
	private enum int numberedHomeAlternative = 7;
	private enum int numberedEnd = 4;
	private enum int numberedEndAlternative = 8;
	private enum int numberedDelete = 3;
	// The byte range a control sequence's final byte lies in.
	private enum int finalFirst = 0x40;
	private enum int finalLast = 0x7E;
	// No key's parameter is larger; clamping digits to it keeps typed-ahead ones from overflowing.
	private enum int maxParameter = 9999;
	// No key's control sequence is longer; a longer one is no key, read and dropped.
	private enum size_t maxSequenceBytes = 32;

	version(Windows) {
		private enum uint windowsProcessedInput = 0x0001;
		private enum uint windowsLineInput = 0x0002;
		private enum uint windowsEchoInput = 0x0004;
		private enum uint windowsVirtualTerminalInput = 0x0200;

		// The console mode `enterRawMode` replaced, for `restoreMode`.
		private struct TerminalState {
			uint mode;
		}
	} else {
		static import core.sys.posix.termios;

		// The terminal attributes `enterRawMode` replaced, for `restoreMode`.
		private struct TerminalState {
			core.sys.posix.termios.termios attributes;
		}
	}

	// Edits a line at the terminal `enterRawMode` switched from `saved`, and records it; null, with `reader.failed` set if a copy was refused, as `read` says.
	private std.typecons.Nullable!(fp.string.String) editAndRecord(ref Reader reader, ref History history, ref const TerminalState saved) {
		auto edited = editLine(reader, history, saved);
		if (edited.isNull || record(history, edited.get.slice)) return edited;
		reader.failed = true;
		fp.string.free(edited.get);
		return typeof(return).init;
	}

	// Whether `descriptor` is a terminal, or on Windows a console.
	private bool isTerminal(fp.io.descriptor.Descriptor descriptor) @trusted {
		version(Windows) {
			static import core.sys.windows.wincon;
			uint mode;
			return core.sys.windows.wincon.GetConsoleMode(fp.io.descriptor.osHandle(descriptor), &mode) != 0;
		} else {
			return core.sys.posix.unistd.isatty(descriptor.raw) == 1;
		}
	}

	// Switches terminal `descriptor` to reading each key as it is pressed, unechoed and unprocessed; returns what to restore, or null if it cannot.
	private std.typecons.Nullable!TerminalState enterRawMode(fp.io.descriptor.Descriptor descriptor) @trusted {
		version(Windows) {
			static import core.sys.windows.wincon;
			static import core.sys.windows.winnls;
			void* console = fp.io.descriptor.osHandle(descriptor);
			TerminalState saved;
			if (!core.sys.windows.wincon.GetConsoleMode(console, &saved.mode)) return typeof(return).init;
			// Virtual terminal input delivers keys as the escape sequences POSIX terminals send.
			immutable raw = (saved.mode & ~(windowsLineInput | windowsEchoInput | windowsProcessedInput)) | windowsVirtualTerminalInput;
			if (!core.sys.windows.wincon.SetConsoleMode(console, raw)) return typeof(return).init;
			cast(void) core.sys.windows.wincon.SetConsoleCP(core.sys.windows.winnls.CP_UTF8);
			cast(void) fp.io.console.enableAnsiColorsAndUTF8();
			return typeof(return)(saved);
		} else {
			TerminalState saved;
			if (core.sys.posix.termios.tcgetattr(descriptor.raw, &saved.attributes) != 0) return typeof(return).init;
			core.sys.posix.termios.termios raw = saved.attributes;
			raw.c_lflag &= ~(core.sys.posix.termios.ICANON | core.sys.posix.termios.ECHO | core.sys.posix.termios.ISIG | core.sys.posix.termios.IEXTEN);
			raw.c_iflag &= ~(core.sys.posix.termios.ICRNL | core.sys.posix.termios.IXON);
			raw.c_cc[core.sys.posix.termios.VMIN] = 1;
			raw.c_cc[core.sys.posix.termios.VTIME] = 0;
			// TCSADRAIN rather than TCSAFLUSH, so keys typed ahead are kept.
			if (core.sys.posix.termios.tcsetattr(descriptor.raw, core.sys.posix.termios.TCSADRAIN, &raw) != 0) return typeof(return).init;
			return typeof(return)(saved);
		}
	}

	// Puts terminal `descriptor` back as `enterRawMode` found it.
	private void restoreMode(fp.io.descriptor.Descriptor descriptor, ref const TerminalState saved) @trusted {
		assert(descriptor.raw >= 0, "only an open terminal has a mode to restore");

		version(Windows) {
			static import core.sys.windows.wincon;
			cast(void) core.sys.windows.wincon.SetConsoleMode(fp.io.descriptor.osHandle(descriptor), saved.mode);
		} else {
			cast(void) core.sys.posix.termios.tcsetattr(descriptor.raw, core.sys.posix.termios.TCSADRAIN, &saved.attributes);
		}
	}

	// The next byte `reader` reads, `endOfInput` once the input has ended, or `readFailed`.
	private int nextByte(ref Reader reader) {
		assert(reader.start <= reader.end, "reader start offset does not exceed end");
		assert(reader.end <= reader.buffer.length, "reader end offset stays within buffer");

		if (reader.start == reader.end) {
			if (reader.ended) return endOfInput;
			if (!refill(reader)) return readFailed;
			if (reader.ended) return endOfInput;
		}

		assert(reader.start < reader.end, "reader buffer has unread bytes");
		immutable byte_ = cast(ubyte) reader.buffer[reader.start];
		++reader.start;
		return byte_;
	}

	// The line being edited, and how it is shown: `cursor` is a byte offset, `shownCursor` the column the terminal's cursor is at.
	private struct Edit {
		fp.string.String text;
		size_t cursor;
		size_t shownCursor;
	}

	// Redraws `edit` on `echo`: back to the line's start, erase, the text, then back to the cursor.
	// False if an allocation was refused.
	private bool redraw(ref Edit edit, fp.io.descriptor.Descriptor echo) {
		assert(edit.cursor <= edit.text.size, "cursor stays within line text length");

		const text = edit.text.slice;
		// A character still arriving byte by byte would be counted wrong; it is drawn once whole.
		size_t lead = edit.cursor;
		while (lead > 0 && text[lead - 1].isContinuation)
			--lead;
		// The byte starting the character before the cursor.
		if (lead > 0) --lead;
		if (edit.cursor > 0 && text[lead].sequenceSize > edit.cursor - lead) return true;
		immutable before = text[0 .. edit.cursor].codepointCount;
		immutable after = text[edit.cursor .. $].codepointCount;
		fp.string.String drawn;
		scope(exit) fp.string.free(drawn);
		bool ok = edit.shownCursor == 0 || drawn.append("\x1b[", edit.shownCursor, 'D');
		ok = ok && drawn.append("\x1b[K", text);
		ok = ok && (after == 0 || drawn.append("\x1b[", after, 'D'));
		if (!ok) return false;
		// Only the display: the line is kept either way.
		cast(void) fp.io.descriptor.writeAll(echo, drawn.slice);
		edit.shownCursor = before;

		assert(edit.shownCursor <= edit.cursor, "a column is never past the byte offset it shows");
		return true;
	}

	// Replaces `edit`'s text with a copy of `text`, the cursor at its end.
	// False, leaving it as it was, if the copy was refused.
	private bool replaceText(ref Edit edit, const(char)[] text) {
		std.typecons.Nullable!(fp.string.String) copy;
		copy = fp.string.clone(text);
		if (copy.isNull) return false;
		fp.string.free(edit.text);
		edit.text = copy.get;
		edit.cursor = edit.text.size;

		assert(edit.cursor == text.size, "the cursor sits at the end of the new text");
		return true;
	}

	// An edit and its history: `draft` saves pre-history text, and `recalled` is the shown entry or the entry count.
	private struct LineEdit {
		Edit edit;
		const(History)* history;
		fp.string.String draft;
		size_t recalled;
	}

	// What a key did: nothing worth a redraw, a change to redraw, or a change an allocation refused.
	private enum Key {
		ignored,
		applied,
		refused,
	}

	// Shows history entry `to`, or the draft at the entry count, keeping the draft when leaving it.
	// False, changing nothing, if a copy was refused.
	private bool recall(ref LineEdit line, size_t to) @trusted {
		assert(to <= line.history.entries.size, "an entry, or the draft just past them, is recalled");

		immutable entries = line.history.entries.size;
		if (line.recalled == entries) {
			std.typecons.Nullable!(fp.string.String) copy;
			copy = fp.string.clone(line.edit.text.slice);
			if (copy.isNull) return false;
			fp.string.free(line.draft);
			line.draft = copy.get;
		}
		const(char)[] shown = to == entries ? line.draft.slice : line.history.entries[to].slice;
		if (!replaceText(line.edit, shown)) return false;
		line.recalled = to;

		assert(line.recalled <= entries, "recalled history index stays within bounds");
		return true;
	}

	// Removes bytes `from` to `to` of `edit`'s text, leaving the cursor where they were.
	// False if the allocator refused.
	private bool removeBytes(ref Edit edit, size_t from, size_t to) {
		assert(from <= to, "a range starts no later than it ends");
		assert(to <= edit.text.size, "the range lies within the text");

		if (!edit.text.replaceRange(from, to - from, "")) return false;
		edit.cursor = from;

		assert(edit.cursor <= edit.text.size, "cursor stays within line text length");
		return true;
	}

	// Where the UTF-8 character before `edit`'s cursor starts, or 0.
	private size_t previousCharacter(ref const Edit edit) {
		assert(edit.cursor <= edit.text.size, "cursor stays within line text length");

		const text = edit.text.slice;
		size_t at = edit.cursor;
		if (at > 0) --at;
		while (at > 0 && text[at].isContinuation)
			--at;

		assert(at <= edit.cursor, "the previous character starts no later than the cursor");
		assert(at == edit.cursor || at == 0 || !text[at].isContinuation, "the result starts a character");
		return at;
	}

	// Where the UTF-8 character at `edit`'s cursor ends, or the text's size.
	private size_t nextCharacter(ref const Edit edit) {
		assert(edit.cursor <= edit.text.size, "cursor stays within line text length");

		const text = edit.text.slice;
		size_t at = edit.cursor;
		if (at < text.size) ++at;
		while (at < text.size && text[at].isContinuation)
			++at;

		assert(at >= edit.cursor, "the next character ends no earlier than the cursor");
		assert(at <= text.size, "offset is within text bounds");
		return at;
	}

	// The parsed result of a terminal control sequence: `final_` names the key, or is `endOfInput` or `readFailed`.
	private struct ControlSequence {
		int final_;
		int parameter;
	}

	// Reads a control sequence's parameter digits and final byte.
	// One past `maxSequenceBytes` gets final byte 0, which `applySequence` ignores.
	private ControlSequence controlSequence(ref Reader reader) {
		int parameter = 0;
		foreach (count; 0 .. maxSequenceBytes) {
			immutable next = nextByte(reader);
			if (next == readFailed) return ControlSequence(readFailed, parameter);
			if (next == endOfInput) return ControlSequence(endOfInput, parameter);
			assert(next <= 0xFF, "a byte is at most 0xFF");
			immutable bool isDigit = next >= '0' && next <= '9';
			if (isDigit && parameter <= maxParameter) parameter = parameter * 10 + (next - '0');
			if (next >= finalFirst && next <= finalLast) return ControlSequence(next, parameter);
		}
		return ControlSequence(0, parameter);
	}

	// Applies the key a control sequence's final byte and parameter name: the arrows, Home, End and Delete.
	private Key applySequence(ref LineEdit line, int final_, int parameter) {
		assert(line.recalled <= line.history.entries.size, "recalled history index stays within bounds");

		immutable entries = line.history.entries.size;
		immutable numbered = final_ == finalNumbered;
		immutable home = final_ == finalHome || (numbered && (parameter == numberedHome || parameter == numberedHomeAlternative));
		immutable end = final_ == finalEnd || (numbered && (parameter == numberedEnd || parameter == numberedEndAlternative));
		bool ok = true;
		if (final_ == finalUp && line.recalled > 0) {
			ok = recall(line, line.recalled - 1);
		} else if (final_ == finalDown && line.recalled < entries) {
			ok = recall(line, line.recalled + 1);
		} else if (final_ == finalRight) {
			line.edit.cursor = nextCharacter(line.edit);
		} else if (final_ == finalLeft) {
			line.edit.cursor = previousCharacter(line.edit);
		} else if (home) {
			line.edit.cursor = 0;
		} else if (end) {
			line.edit.cursor = line.edit.text.size;
		} else if (numbered && parameter == numberedDelete) {
			immutable next = nextCharacter(line.edit);
			if (next > line.edit.cursor) ok = removeBytes(line.edit, line.edit.cursor, next);
		} else {
			return Key.ignored;
		}

		assert(line.edit.cursor <= line.edit.text.size, "cursor stays within line text length");
		return ok ? Key.applied : Key.refused;
	}

	// Applies `key`, a control key or a byte of typed text: Backspace, Ctrl-D, Ctrl-A, Ctrl-E, or an insertion at the cursor.
	private Key applyByte(ref Edit edit, int key) {
		assert(key >= 0, "a key is a byte");
		assert(key <= 0xFF, "a key is a byte");
		assert(edit.cursor <= edit.text.size, "cursor stays within line text length");

		bool ok = true;
		if (key == keyBackspace || key == keyCtrlH) {
			if (edit.cursor > 0) ok = removeBytes(edit, previousCharacter(edit), edit.cursor);
		} else if (key == keyCtrlD) {
			immutable next = nextCharacter(edit);
			if (next > edit.cursor) ok = removeBytes(edit, edit.cursor, next);
		} else if (key == keyCtrlA) {
			edit.cursor = 0;
		} else if (key == keyCtrlE) {
			edit.cursor = edit.text.size;
		} else if (key >= firstPrintable) {
			if (edit.text.size >= maxPieceBytes) return Key.refused;
			immutable char[1] typed = [cast(char) key];
			ok = edit.text.replaceRange(edit.cursor, 0, typed[]);
			if (ok) ++edit.cursor;
		} else {
			return Key.ignored;
		}
		return ok ? Key.applied : Key.refused;
	}

	// Applies the escape-led key at `line`'s terminal, reading the rest of its sequence; `Key.ignored` for one that names no key.
	private Key applyEscape(ref Reader reader, ref LineEdit line) {
		immutable kind = nextByte(reader);
		if (kind == readFailed) return Key.refused;
		if (kind != '[' && kind != 'O') return Key.ignored;
		immutable sequence = controlSequence(reader);
		if (sequence.final_ == readFailed) return Key.refused;
		return applySequence(line, sequence.final_, sequence.parameter);
	}

	// Edits one line at the raw-mode terminal, recalling `history`.
	// Null at end of input, or with `reader.failed` after a failed read, refusal or Ctrl-C.
	private std.typecons.Nullable!(fp.string.String) editLine(ref Reader reader, ref const History history, ref const TerminalState saved) @trusted {
		bool restored = false;
		void restore() {
			if (!restored) restoreMode(reader.descriptor, saved);
			restored = true;
		}
		scope(exit) restore();
		LineEdit line;
		line.history = &history;
		line.recalled = history.entries.size;
		scope(exit) fp.string.free(line.draft);
		for (;;) {
			assert(line.edit.cursor <= line.edit.text.size, "cursor stays within line text length");
			immutable next = nextByte(reader);
			if (next == endOfInput || (next == keyCtrlD && line.edit.text.size == 0)) {
				// The input ended, or Ctrl-D on an empty line ends it as the terminal's end-of-file would; the newline is only for the display.
				cast(void) fp.io.descriptor.writeAll(reader.echo, "\r\n");
				if (line.edit.text.size > 0) return typeof(return)(line.edit.text);
				fp.string.free(line.edit.text);
				return typeof(return).init;
			}
			if (next != readFailed && reader.afterCarriageReturn) {
				reader.afterCarriageReturn = false;
				if (next == '\n') continue;
			}
			if (next == '\r' || next == '\n') {
				reader.afterCarriageReturn = next == '\r';
				cast(void) fp.io.descriptor.writeAll(reader.echo, "\r\n");
				return typeof(return)(line.edit.text);
			}
			// A failed read and Ctrl-C abandon the line as a refusal does.
			Key key = Key.refused;
			if (next == keyCtrlC) {
				// The terminal is restored first, so a SIGINT that ends the process leaves it usable.
				cast(void) fp.io.descriptor.writeAll(reader.echo, "^C\r\n");
				restore();
				static import core.stdc.signal;
				cast(void) core.stdc.signal.raise(core.stdc.signal.SIGINT);
			} else if (next == keyEscape) {
				key = applyEscape(reader, line);
			} else if (next != readFailed) {
				key = applyByte(line.edit, next);
			}
			if (key == Key.ignored) continue;
			if (key == Key.refused || !redraw(line.edit, reader.echo)) {
				reader.failed = true;
				fp.string.free(line.edit.text);
				return typeof(return).init;
			}
		}
	}
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	// More allocations than one read takes, so a loop raising the budget always ends.
	private enum size_t budgetLimit = 64;
}

@system unittest {
	static import core.stdc.stdio;
	static import fp.io.file;
	static import fp.testing;
	auto path = fp.testing.temporaryFile();
	assert(!path.isNull, "a temporary file name is made");
	scope(exit) fp.string.free(path);
	scope(exit) cast(void) fp.io.file.removeFile(fp.string.slice(path));
	core.stdc.stdio.FILE* file = core.stdc.stdio.fopen(path.ptr, "w+b");
	assert(file !is null, "the temporary file opens");
	scope(exit) cast(void) core.stdc.stdio.fclose(file);
	immutable descriptor = fp.io.descriptor.Descriptor(core.stdc.stdio.fileno(file));

	// The first line's `\r` is the last byte of the first read and its `\n` the first of the next.
	static char[readerBufferSize - 1] long_ = 'x';
	assert(!fp.io.console.print(descriptor, long_[], "\r\none\r\ntwo\n\rthree\r", 42, '\n', '€', 1.5).isNull, "writing the input succeeds");

	core.stdc.stdio.rewind(file);
	Reader reader;
	reader.descriptor = descriptor;
	auto first = read(reader, Split.lines);
	assert(!first.isNull, "the first line reads");
	assert(fp.string.slice(first.get) == long_[], "a line filling the buffer reads whole");
	fp.string.free(first.get);
	static immutable string[] lines = ["one", "two", "", "three", "42", "€1.5"];
	foreach (want; lines) {
		auto line = read(reader, Split.lines);
		assert(!line.isNull, "each line reads");
		assert(!reader.failed, "no read fails");
		assert(fp.string.slice(line.get) == want, "lines split at \\n, \\r\\n and lone \\r");
		fp.string.free(line.get);
	}
	assert(read(reader, Split.lines).isNull, "the input has ended");
	assert(!reader.failed, "the end of the input is no failure");
	assert(read(reader, Split.lines).isNull, "an ended input stays ended");

	// Words skip every whitespace run; tokens end at each delimiter, so two in a row end an empty one, and a last one needs none.
	void rewrite(const(char)[] text) {
		assert(core.stdc.stdio.fclose(file) == 0, "closing the file succeeds");
		assert(fp.io.file.writeFile(fp.string.slice(path), text), "rewriting the file succeeds");
		file = core.stdc.stdio.fopen(path.ptr, "r+b");
		assert(file !is null, "reopening the file succeeds");
	}
	void expect(Split split, const(char)[] delimiters, const(string)[] expected) {
		Reader pieces;
		pieces.descriptor = fp.io.descriptor.Descriptor(core.stdc.stdio.fileno(file));
		foreach (want; expected) {
			auto piece = read(pieces, split, null, delimiters);
			assert(!piece.isNull, "each piece reads");
			assert(!pieces.failed, "no read fails");
			assert(fp.string.slice(piece.get) == want, "each piece ends at the next delimiter");
			fp.string.free(piece.get);
		}
		assert(read(pieces, split, null, delimiters).isNull, "the input ends after the last piece");
		assert(!pieces.failed, "the end of the input is no failure");
	}
	rewrite("  one two\t\tthree\r\n\nfour ");
	static immutable string[] words = ["one", "two", "three", "four"];
	expect(Split.words, null, words);
	rewrite("a,b,,c;d");
	static immutable string[] tokens = ["a", "b", "", "c", "d"];
	expect(Split.tokens, ",;", tokens);
	rewrite("a,b,");
	static immutable string[] trailing = ["a", "b"];
	expect(Split.tokens, ",", trailing);
	rewrite("whole");
	static immutable string[] whole = ["whole"];
	expect(Split.tokens, null, whole);
	rewrite(" \n\t ");
	expect(Split.words, null, null);

	// One reader may switch between splits; a word ended by `\r` takes the `\n` after it, as a line does.
	rewrite("cmd arg\r\nrest of line\n");
	Reader mixed;
	mixed.descriptor = fp.io.descriptor.Descriptor(core.stdc.stdio.fileno(file));
	static immutable string[] switched = ["cmd", "arg", "rest of line"];
	foreach (i, want; switched) {
		auto piece = read(mixed, i < 2 ? Split.words : Split.lines);
		assert(!piece.isNull, "each piece reads");
		assert(fp.string.slice(piece.get) == want, "switching splits continues where the last read stopped");
		fp.string.free(piece.get);
	}

	// A history keeps a copy of each piece returned, oldest first, and only the latest `limit` when it has one.
	rewrite("first\nsecond\nthird\n");
	Reader recorded;
	recorded.descriptor = fp.io.descriptor.Descriptor(core.stdc.stdio.fileno(file));
	History history;
	history.limit = 2;
	scope(exit) free(history);
	foreach (_; 0 .. 3) {
		auto line = read(recorded, Split.lines, &history);
		assert(!line.isNull, "each line reads");
		fp.string.free(line.get);
	}
	assert(fp.dynarray.size(history.entries) == 2, "the history keeps its limit");
	assert(fp.string.slice(history.entries[0]) == "second", "the oldest entry past the limit was dropped");
	assert(fp.string.slice(history.entries[1]) == "third", "the newest entry is last");
	free(history);
	assert(history.entries.isNull, "freeing empties the history");
	assert(history.limit == 2, "freeing keeps the limit");

	// A refused allocation, for the piece or its copy, or a failed read loses the piece, says so, and leaves the history as it was.
	History unlimited;
	scope(exit) free(unlimited);
	bool readOnce = false;
	foreach (budget; 0 .. budgetLimit) {
		rewrite("kept\n");
		Reader rationed;
		rationed.descriptor = fp.io.descriptor.Descriptor(core.stdc.stdio.fileno(file));
		const previous = fp.testing.limitAllocations(budget);
		auto line = read(rationed, Split.lines, &unlimited);
		fp.testing.restoreAllocator(previous);
		if (line.isNull) {
			assert(rationed.failed, "a refused read reports the failure");
			assert(unlimited.entries.isNull, "a refused read records nothing");
			continue;
		}
		fp.string.free(line.get);
		assert(fp.dynarray.size(unlimited.entries) == 1, "a granted read records the line once");
		assert(fp.string.slice(unlimited.entries[0]) == "kept", "the history holds the line");
		readOnce = true;
		break;
	}
	assert(readOnce, "some budget let the read through");
	Reader closed;
	assert(read(closed, Split.lines).isNull, "a reader on no descriptor reads nothing");
	assert(closed.failed, "a reader on no descriptor reports a failure");
}

// Line editing at a terminal: keys edit the line, the history is recalled, and the terminal is put back as it was.
version(lineEditing) {
	version(Posix) {
		@system unittest {
			static import core.stdc.signal;
			static import core.sys.posix.fcntl;
			static import core.sys.posix.stdlib;
			static import core.sys.posix.termios;
			static import fp.testing;
			immutable master = fp.io.descriptor.Descriptor(core.sys.posix.stdlib.posix_openpt(core.sys.posix.fcntl.O_RDWR | core.sys.posix.fcntl.O_NOCTTY));
			assert(master.raw >= 0, "a pseudo-terminal opens");
			assert(core.sys.posix.stdlib.grantpt(master.raw) == 0, "the pseudo-terminal is granted");
			assert(core.sys.posix.stdlib.unlockpt(master.raw) == 0, "the pseudo-terminal is unlocked");
			bool masterOpen = true;
			scope(exit) if (masterOpen) cast(void) core.sys.posix.unistd.close(master.raw);
			assert(core.sys.posix.fcntl.fcntl(master.raw, core.sys.posix.fcntl.F_SETFL, core.sys.posix.fcntl.O_NONBLOCK) == 0, "the master side stops blocking");
			immutable terminal = fp.io.descriptor.Descriptor(core.sys.posix.fcntl.open(core.sys.posix.stdlib.ptsname(master.raw), core.sys.posix.fcntl.O_RDWR | core.sys.posix.fcntl.O_NOCTTY));
			assert(terminal.raw >= 0, "the terminal side opens");
			assert(isTerminal(terminal), "the terminal side is a terminal");
			assert(!isTerminal(fp.io.descriptor.Descriptor.init), "no descriptor is no terminal");
			scope(exit) cast(void) core.sys.posix.unistd.close(terminal.raw);
			// Raw from the start, so keys written below reach the reader as typed rather than through the line discipline.
			const cooked = enterRawMode(terminal);
			assert(!cooked.isNull, "the terminal switches to raw mode");
			core.sys.posix.termios.termios before;
			assert(core.sys.posix.termios.tcgetattr(terminal.raw, &before) == 0, "the raw attributes read");
			assert(enterRawMode(fp.io.descriptor.Descriptor.init).isNull, "no descriptor has a mode to switch");

			Reader reader;
			reader.descriptor = terminal;
			reader.echo = terminal;
			History history;
			scope(exit) free(history);
			assert(record(history, "first"), "recording an entry succeeds");
			assert(record(history, "second"), "recording an entry succeeds");
			char[256] shown;
			// Types `keys` at the terminal and reads the line they edit, discarding what the editing showed.
			std.typecons.Nullable!(fp.string.String) typed(const(char)[] keys) {
				assert(fp.io.descriptor.writeAll(master, keys), "typing the keys succeeds");
				auto line = read(reader, Split.lines, &history);
				while (fp.io.descriptor.readSome(master, shown[]) > 0) {}
				core.sys.posix.termios.termios after;
				assert(core.sys.posix.termios.tcgetattr(terminal.raw, &after) == 0, "the attributes read after editing");
				assert(after.c_lflag == before.c_lflag, "editing puts the local modes back");
				assert(after.c_iflag == before.c_iflag, "editing puts the input modes back");
				return line;
			}
			void expectLine(const(char)[] keys, const(char)[] expected) {
				auto line = typed(keys);
				assert(!line.isNull, "the edited line reads");
				assert(!reader.failed, "editing does not fail");
				scope(exit) fp.string.free(line.get);
				assert(fp.string.slice(line.get) == expected, "the keys produce the edited line");
				assert(fp.string.slice(history.entries[fp.dynarray.size(history.entries) - 1]) == expected, "the edited line is recorded");
			}

			// Up and Down walk the history and back to the draft; Left and Backspace edit what was recalled.
			expectLine("x\x1b[A\x1b[A\x1b[B\x1b[B\x1b[A!\x1b[D\x1b[D\x7f\r", "secod!");
			// The `\n` after Enter's `\r` is part of that break; cursor keys move by whole characters.
			expectLine("\né\x1b[Da\x1b[H>\x1bOF<\x01\x1b[3~\r", "aé<");
			// Ctrl-D deletes inside a line; the other spellings of Home and End work; unknown keys and sequences change nothing.
			expectLine("abc\x01\x04\x1b[4~\x1b[1~\x1b[Z\x1bx\x05!\x02\x1b[7~\x1b[8~\x08\x1b[3~!\r", "bc!");
			// Up stops at the oldest entry and Down at the line being typed.
			expectLine("\x1b[A\x1b[A\x1b[A\x1b[A\x1b[A\x1b[A\x1b[A\r", "first");
			// A parameter longer than any key's number is no key, rather than one its digits overflow into.
			expectLine("ab\x1b[D\x1b[42949672963~\r", "ab");
			expectLine("é\x1b[H\x1b[C!\r", "é!");
			// A sequence longer than `maxSequenceBytes` names no key.
			expectLine("a\x1b[11111111111111111111111111111111\r", "a");
			expectLine("\x1b[B\x1b[Bz\x1b[C\x1b[D\x1b[D\x1b[D\r", "z");

			// Ctrl-D on an empty line ends the input, recording nothing.
			immutable entries = fp.dynarray.size(history.entries);
			const ended = typed("\x04");
			assert(ended.isNull, "Ctrl-D on an empty line ends the input");
			assert(!reader.failed, "ending the input is no failure");
			assert(fp.dynarray.size(history.entries) == entries, "ending the input records nothing");

			// Ctrl-C restores the terminal and raises SIGINT; ignored, it abandons the line.
			auto previousHandler = core.stdc.signal.signal(core.stdc.signal.SIGINT, core.stdc.signal.SIG_IGN);
			const interrupted = typed("ab\x03");
			cast(void) core.stdc.signal.signal(core.stdc.signal.SIGINT, previousHandler);
			assert(interrupted.isNull, "Ctrl-C abandons the line");
			assert(reader.failed, "an abandoned line is a failed read");
			assert(fp.dynarray.size(history.entries) == entries, "an abandoned line records nothing");

			// A refused allocation, while editing, recalling or recording, abandons the line as a failed read.
			bool editedOnce = false;
			foreach (budget; 0 .. budgetLimit) {
				assert(core.sys.posix.termios.tcflush(terminal.raw, core.sys.posix.termios.TCIFLUSH) == 0, "flushing the terminal succeeds");
				Reader rationed;
				rationed.descriptor = terminal;
				rationed.echo = terminal;
				assert(fp.io.descriptor.writeAll(master, "q\x1b[A\r"), "typing the keys succeeds");
				const previous = fp.testing.limitAllocations(budget);
				auto line = read(rationed, Split.lines, &history);
				fp.testing.restoreAllocator(previous);
				while (fp.io.descriptor.readSome(master, shown[]) > 0) {}
				if (line.isNull) {
					assert(rationed.failed, "a refused edit is a failed read");
					assert(fp.dynarray.size(history.entries) == entries, "a refused edit records nothing");
					continue;
				}
				scope(exit) fp.string.free(line.get);
				assert(fp.string.slice(line.get) == "z", "Up recalled the newest entry");
				assert(fp.dynarray.size(history.entries) == entries + 1, "a granted edit is recorded");
				editedOnce = true;
				break;
			}
			assert(editedOnce, "some budget let the edit through");

			// A read that fails, here a terminal with nothing to read that will not wait, abandons the line.
			assert(core.sys.posix.termios.tcflush(terminal.raw, core.sys.posix.termios.TCIFLUSH) == 0, "flushing the terminal succeeds");
			immutable flags = core.sys.posix.fcntl.fcntl(terminal.raw, core.sys.posix.fcntl.F_GETFL);
			assert(core.sys.posix.fcntl.fcntl(terminal.raw, core.sys.posix.fcntl.F_SETFL, flags | core.sys.posix.fcntl.O_NONBLOCK) == 0, "the terminal stops blocking");
			Reader waiting;
			waiting.descriptor = terminal;
			waiting.echo = terminal;
			assert(read(waiting, Split.lines, &history).isNull, "a read that would wait gets nothing");
			assert(waiting.failed, "a read that would wait is a failure");
			assert(core.sys.posix.fcntl.fcntl(terminal.raw, core.sys.posix.fcntl.F_SETFL, flags) == 0, "the terminal blocks again");
			// Input that is not a terminal is read as from any descriptor, even when the echo is one.
			Reader notTerminal;
			notTerminal.echo = terminal;
			assert(read(notTerminal, Split.lines, &history).isNull, "a reader on no descriptor reads nothing");
			assert(notTerminal.failed, "a reader on no descriptor reports a failure");

			// When the terminal hangs up, what was already read is the last line, and then the input has ended.
			static immutable char[7] partial = "partial";
			reader.buffer[0 .. 7] = partial[];
			reader.start = 0;
			reader.end = 7;
			cast(void) core.sys.posix.unistd.close(master.raw);
			masterOpen = false;
			auto cutOff = read(reader, Split.lines, &history);
			assert(!cutOff.isNull, "what was read before the hang-up is a line");
			assert(fp.string.slice(cutOff.get) == "partial", "the last line holds what was buffered");
			fp.string.free(cutOff.get);
			assert(read(reader, Split.lines, &history).isNull, "after the hang-up the input has ended");
			assert(!reader.failed, "a hang-up is the end of the input, not a failure");
			restoreMode(terminal, cooked.get);
		}
	}
}
