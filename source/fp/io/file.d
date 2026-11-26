/// Paths, whole-file reading, writing, and removal, and read-only or writable memory-mapped files.
///
/// Examples:
/// ---
/// import fp.string : size;
/// auto text = readFile("dub.json");
/// assert(!text.isNull);
/// assert(text.get.size > 0);
/// fp.string.free(text.get);
/// auto mapped = map("dub.json");
/// assert(!mapped.isNull);
/// assert(mapped.get.bytes.length > 0);
/// mapped.get.free();
/// ---
module fp.io.file;

static import core.stdc.stdio;
static import fp.dynarray;
static import fp.io.descriptor;
public import fp.io.descriptor : free, map, mapForWriting, MappedFile, OpenMode, sync, WritableMappedFile;
static import fp.string;
import fp.string : size;
static import fp.string.utf;
static import std.typecons;

@nogc nothrow:


// --- paths -------------------------------------------------------------------

/// The directory portion of `path`: the slice before its last `/` or `\`, which is empty for a path whose only separator leads it, or null if `path` has no separator.
/// It cannot fail.
///
/// Params:
///   path = File system path.
///
/// Returns: Slice before the final path separator, or null if there is none.
///
/// Examples:
/// ---
/// assert(directoryOf("a/b/c.d") == "a/b");
/// assert(directoryOf("file.d") == "");
/// assert(directoryOf("/root") == "");
/// ---
const(char)[] directoryOf(const(char)[] path) {
	size_t end = path.length;
	while (end > 0 && path[end - 1] != '/' && path[end - 1] != '\\')
		--end;
	return end == 0 ? null : path[0 .. end - 1];
}

/// Joins `base` and `leaf` with `/` into a new fp string the caller frees; returns a copy of `leaf` when `base` is empty or `leaf` starts with a separator.
/// Returns null if an allocation was refused.
///
/// Params:
///   base = Leading directory path.
///   leaf = Trailing path component or relative path.
///
/// Returns: Joined `String`, or an empty `Nullable` if allocation was refused.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto joined = joinPath("dir", "file.d").get;
/// scope(exit) fp.string.free(joined);
/// assert(fp.string.equal(joined, "dir/file.d"));
/// ---
std.typecons.Nullable!(fp.string.String) joinPath(const(char)[] base, const(char)[] leaf) {
	if (base.length == 0 || (leaf.length != 0 && (leaf[0] == '/' || leaf[0] == '\\')))
		return fp.string.clone(leaf);
	if (base[$ - 1] == '/' || base[$ - 1] == '\\')
		return fp.string.joined(base, leaf);
	return fp.string.joined(base, '/', leaf);
}


// --- reading -----------------------------------------------------------------

/// The whole of the file at `path`, as a new `fp.string.String` the caller frees; an empty file is an empty `String`.
///
/// Returns null if the file cannot be opened or read, `path` names a directory, the file holds more than `fp.io.descriptor.maxReadBytes`, an allocation is refused, or, on Windows, `path` is not valid UTF-8.
///
/// Params:
///   path = File system path.
///
/// Returns: File contents as a `String`, or an empty `Nullable` on open, read, or allocation failure.
///
/// Examples:
/// ---
/// assert(readFile("no/such/file").isNull);
/// ---
std.typecons.Nullable!(fp.string.String) readFile(const(char)[] path) {
	const descriptor = fp.io.descriptor.openFile(path, OpenMode.read);
	if (descriptor.isNull) return typeof(return).init;
	scope(exit) cast(void) fp.io.descriptor.close(descriptor.get);
	return fp.io.descriptor.readAll(descriptor.get);
}


// --- writing -----------------------------------------------------------------

/// Writes `text` to the file at `path`, creating the file if there is none; `mode` says whether an existing file's contents are replaced, the default, or appended to (`OpenMode.replace` or `OpenMode.append`).
///
/// Returns false if the file cannot be opened, written or closed, the path's copy is refused, or, on Windows, `path` is not valid UTF-8; a file that was opened may then hold part of `text`.
///
/// Params:
///   path = File system path.
///   text = Bytes to write to the file.
///   mode = Whether to replace an existing file or append to it.
///
/// Returns: True if the file was opened, written, and closed cleanly.
///
/// Examples:
/// ---
/// assert(writeFile("bin/fp-io-write-example", "a"));
/// assert(writeFile("bin/fp-io-write-example", "b", OpenMode.append));
/// static import fp.string;
/// auto written = readFile("bin/fp-io-write-example").get;
/// assert(fp.string.equal(written, "ab"));
/// fp.string.free(written);
/// assert(removeFile("bin/fp-io-write-example"));
/// assert(!writeFile("no/such/directory/file", "text"));
/// ---
bool writeFile(const(char)[] path, const(char)[] text, OpenMode mode = OpenMode.replace) {
	assert(mode == OpenMode.replace || mode == OpenMode.append, "a file is written by replacing or appending");
	assert(text.ptr !is null || text.size == 0, "a non-empty text has a non-null pointer");

	const descriptor = fp.io.descriptor.openFile(path, mode);
	if (descriptor.isNull) return false;
	immutable wrote = fp.io.descriptor.writeAll(descriptor.get, text);
	return fp.io.descriptor.close(descriptor.get) & wrote;
}

/// Removes the file at `path`.
///
/// Returns false if it cannot be removed, such as when there is none, the path's copy is refused, or, on Windows, `path` is not valid UTF-8.
///
/// Params:
///   path = File system path.
///
/// Returns: True if the file was deleted, or false if removal or path copy failed.
///
/// Examples:
/// ---
/// assert(writeFile("bin/fp-io-remove-example", "x"));
/// assert(removeFile("bin/fp-io-remove-example"));
/// assert(!removeFile("bin/fp-io-remove-example"));
/// ---
bool removeFile(const(char)[] path) @trusted {
	version(Windows) {
		auto name = fp.string.utf.utf16(path).get(fp.dynarray.DynamicArray!wchar.init);
		if (name.isNull) return false;
		scope(exit) fp.dynarray.free(name);
		return _wremove(name.ptr) == 0;
	} else {
		auto name = fp.string.clone(path).get(fp.string.String.init);
		if (name.isNull) return false;
		scope(exit) fp.string.free(name);
		assert(fp.string.size(name) == path.size, "the path copy holds the whole path");
		return core.stdc.stdio.remove(name.ptr) == 0;
	}
}


// --- mapping -----------------------------------------------------------------

/// The file at `path` mapped into memory read-only.
/// Writes to the file while it is mapped may show through `bytes`.
/// On POSIX, truncating it makes reading past its new end raise `SIGBUS`; on Windows, a write that would truncate it, such as `writeFile`, fails while it is mapped.
///
/// Returns null if the file cannot be opened, measured or mapped, `path` names a directory, an allocation is refused, or, on Windows, `path` is not valid UTF-8.
///
/// Params:
///   path = File system path.
///
/// Returns: Read-only `MappedFile`, or an empty `Nullable` on failure.
///
/// Examples:
/// ---
/// assert(map("no/such/file").isNull);
/// ---
std.typecons.Nullable!MappedFile map(const(char)[] path) {
	const descriptor = fp.io.descriptor.openFile(path, OpenMode.read);
	if (descriptor.isNull) return typeof(return).init;
	scope(exit) cast(void) fp.io.descriptor.close(descriptor.get);
	return fp.io.descriptor.map(descriptor.get);
}

/// The file at `path` mapped into memory for reading and writing.
/// The mapping is shared, so other readers of the file see what is written to it, and it has the file's size, so it cannot grow the file.
///
/// Returns null if the file cannot be opened for writing, measured or mapped, `path` names a directory, an allocation is refused, or, on Windows, `path` is not valid UTF-8.
///
/// Params:
///   path = File system path.
///
/// Returns: Read-write `WritableMappedFile`, or an empty `Nullable` on failure.
///
/// Examples:
/// ---
/// static import fp.string;
/// assert(writeFile("bin/fp-io-example", "cat"));
/// auto file = mapForWriting("bin/fp-io-example");
/// file.get.bytes[0] = 'b';
/// assert(free(file.get));
/// auto text = readFile("bin/fp-io-example");
/// assert(fp.string.slice(text.get) == "bat");
/// fp.string.free(text.get);
/// assert(mapForWriting("no/such/file").isNull);
/// ---
std.typecons.Nullable!WritableMappedFile mapForWriting(const(char)[] path) {
	const descriptor = fp.io.descriptor.openFile(path, OpenMode.update);
	if (descriptor.isNull) return typeof(return).init;
	auto mapped = fp.io.descriptor.mapForWriting(descriptor.get);
	static if (fp.io.descriptor.usesMemoryMapping) {
		cast(void) fp.io.descriptor.close(descriptor.get);
		return mapped;
	} else {
		if (mapped.isNull) {
			cast(void) fp.io.descriptor.close(descriptor.get);
			return typeof(return).init;
		}
		mapped.get.closeOnFree = true;
		return mapped;
	}
}


// --- helpers -----------------------------------------------------------------

version(Windows) {
	// The C runtime's wide-path remove, which druntime does not declare.
	private extern(C) int _wremove(const(wchar)* path);
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	// More allocations than reading or mapping a test file takes, so a loop raising the budget always ends.
	private enum size_t budgetLimit = 64;
}

@system unittest {
	static import fp.testing;
	auto path = fp.testing.temporaryFile();
	assert(!path.isNull, "a temporary file name is made");
	scope(exit) fp.string.free(path);
	const name = fp.string.slice(path);
	scope(exit) cast(void) removeFile(name);
	auto directoryPath = fp.testing.temporaryDirectory();
	assert(!directoryPath.isNull, "a temporary directory name is made");
	scope(exit) fp.string.free(directoryPath);
	const directory = fp.string.slice(directoryPath);
	const empty = readFile(name);
	assert(!empty.isNull, "an empty file reads");
	assert(empty.get.isNull, "an empty file reads as the empty string");

	static char[100_000] content;
	foreach (i, ref character; content)
		character = cast(char) ('a' + i % 26);
	assert(writeFile(name, content[]), "writing a large file succeeds");
	auto contents = readFile(name);
	assert(!contents.isNull, "the written file reads back");
	assert(fp.string.slice(contents.get) == content[], "the file holds what was written");
	fp.string.free(contents.get);

	// Refusals reach both the path's copy, which only a path too long for the stack buffer needs, and the text.
	fp.string.String longPath;
	scope(exit) fp.string.free(longPath);
	assert(fp.string.concatenate(longPath, directory), "building the long path succeeds");
	assert(fp.string.concatenate(longPath, "/"), "building the long path succeeds");
	// Long without any long component.
	foreach (i; 0 .. 128)
		assert(fp.string.concatenate(longPath, "./"), "building the long path succeeds");
	assert(fp.string.concatenate(longPath, "long"), "building the long path succeeds");
	assert(fp.string.size(longPath) >= 256, "the path is too long for the stack buffer");
	const longName = fp.string.slice(longPath);
	assert(writeFile(longName, content[]), "writing through a long path succeeds");
	scope(exit) cast(void) removeFile(longName);
	const(char)[][2] candidates;
	candidates[0] = name;
	candidates[1] = longName;
	foreach (candidate; candidates) {
		bool readOnce = false;
		foreach (budget; 0 .. budgetLimit) {
			const previous = fp.testing.limitAllocations(budget);
			auto rationed = readFile(candidate);
			fp.testing.restoreAllocator(previous);
			if (rationed.isNull) continue;
			assert(fp.string.slice(rationed.get) == content[], "a read that got its allocations holds the whole file");
			fp.string.free(rationed.get);
			readOnce = true;
			break;
		}
		assert(readOnce, "some budget let the read through");
	}
	assert(readFile(directory).isNull, "a directory does not read as a file");

	// Mapping sees the same bytes; an empty file maps to nothing, and a directory does not map.
	auto mapped = map(name);
	assert(!mapped.isNull, "the file maps");
	assert(mapped.get.bytes == content[], "the mapping holds the file's bytes");
	version(Windows) {
		assert(!writeFile(name, "x"), "Windows refuses to truncate a mapped file");
		assert(mapped.get.bytes == content[], "a refused write leaves the mapping alone");
	}
	free(mapped.get);
	assert(map(directory).isNull, "a directory does not map");

	// A writable mapping's changes reach the file through sync and free.
	auto writable = mapForWriting(name);
	assert(!writable.isNull, "the file maps for writing");
	assert(writable.get.bytes == content[], "the writable mapping holds the file's bytes");
	writable.get.bytes[0] = '<';
	assert(sync(writable.get), "syncing a mapping succeeds");
	auto synced = readFile(name);
	assert(fp.string.slice(synced.get)[0 .. 2] == "<b", "a synced change reaches the file");
	fp.string.free(synced.get);
	writable.get.bytes[$ - 1] = '>';
	assert(free(writable.get), "freeing a mapping succeeds");
	assert(writable.get.bytes is null, "a freed mapping is empty");
	auto changed = readFile(name);
	assert(fp.string.slice(changed.get)[0] == '<', "the synced change stays");
	assert(fp.string.slice(changed.get)[$ - 1] == '>', "a change made before free reaches the file");
	assert(fp.string.slice(changed.get)[1 .. $ - 1] == content[1 .. $ - 1], "the unchanged bytes stay");
	fp.string.free(changed.get);
	assert(mapForWriting(directory).isNull, "a directory does not map for writing");
	bool mappedOnce = false;
	foreach (budget; 0 .. budgetLimit) {
		const previous = fp.testing.limitAllocations(budget);
		auto rationed = mapForWriting(longName);
		fp.testing.restoreAllocator(previous);
		if (rationed.isNull) continue;
		assert(rationed.get.bytes.size == content.length, "a mapping that got its allocations covers the file");
		assert(free(rationed.get), "freeing the mapping succeeds");
		mappedOnce = true;
		break;
	}
	assert(mappedOnce, "some budget let the mapping through");

	// Writing replaces, appending adds, and both create the file.
	assert(writeFile(name, "first"), "replacing succeeds");
	assert(writeFile(name, " second", OpenMode.append), "appending succeeds");
	auto both = readFile(name);
	assert(fp.string.slice(both.get) == "first second", "the append follows the replacement");
	fp.string.free(both.get);
	assert(writeFile(name, ""), "writing nothing succeeds");
	auto cleared = map(name);
	assert(!cleared.isNull, "an empty file maps");
	assert(cleared.get.bytes is null, "an empty file maps to nothing");
	free(cleared.get);
	auto clearedWritable = mapForWriting(name);
	assert(!clearedWritable.isNull, "an empty file maps for writing");
	assert(clearedWritable.get.bytes is null, "an empty file maps to nothing");
	assert(sync(clearedWritable.get), "syncing an empty mapping succeeds");
	assert(free(clearedWritable.get), "freeing an empty mapping succeeds");
	assert(removeFile(name), "removing the file succeeds");
	assert(!removeFile(name), "a removed file cannot be removed again");
	assert(mapForWriting(name).isNull, "a missing file does not map for writing");
	assert(writeFile(name, "new", OpenMode.append), "appending creates a missing file");
	assert(writeFile(name, "newer"), "replacing an existing file succeeds");
	mapped = map(name);
	assert(mapped.get.bytes == "newer", "the replacement is what maps");
	free(mapped.get);

	// The read-in-place fallback's free and sync run on every platform, even where virtual memory mapping is used.
	auto text = readFile(name);
	auto readIn = MappedFile(bytes: fp.string.slice(text.get), read: true);
	free(readIn);
	assert(readIn.bytes is null, "freeing a read-in file empties it");
	auto writableText = readFile(name);
	const opened = fp.io.descriptor.openFile(name, OpenMode.update);
	assert(!opened.isNull, "the file opens for updating");
	auto writableReadIn = WritableMappedFile(bytes: fp.string.slice(writableText.get), descriptor: opened.get, closeOnFree: true);
	writableReadIn.bytes[0] = 'N';
	assert(sync(writableReadIn), "syncing a read-in file writes it back");
	writableReadIn.bytes[1] = 'E';
	assert(free(writableReadIn), "freeing a read-in file writes it back");
	assert(writableReadIn.bytes is null, "a freed read-in file is empty");
	mapped = map(name);
	assert(mapped.get.bytes == "NEwer", "both write-backs reached the file");
	free(mapped.get);
	assert(writeFile(name, "newer"), "restoring the file succeeds");

	// A UTF-8 path names the same file everywhere, rather than being read in Windows' ANSI code page.
	auto unicodePath = fp.string.joined(name, "-é😀").get;
	assert(!unicodePath.isNull, "joining the path succeeds");
	scope(exit) fp.string.free(unicodePath);
	const unicodeName = fp.string.slice(unicodePath);
	assert(writeFile(unicodeName, "uni"), "writing through a UTF-8 path succeeds");
	assert(writeFile(unicodeName, "code", OpenMode.append), "appending through a UTF-8 path succeeds");
	auto unicodeText = readFile(unicodeName);
	assert(!unicodeText.isNull, "reading through a UTF-8 path succeeds");
	assert(fp.string.slice(unicodeText.get) == "unicode", "the UTF-8 path names one file throughout");
	fp.string.free(unicodeText.get);
	auto unicodeMapped = map(unicodeName);
	assert(!unicodeMapped.isNull, "mapping through a UTF-8 path succeeds");
	assert(unicodeMapped.get.bytes == "unicode", "the mapping holds the file's bytes");
	free(unicodeMapped.get);
	auto unicodeWritable = mapForWriting(unicodeName);
	assert(!unicodeWritable.isNull, "mapping for writing through a UTF-8 path succeeds");
	assert(unicodeWritable.get.bytes == "unicode", "the writable mapping holds the file's bytes");
	assert(free(unicodeWritable.get), "freeing the mapping succeeds");
	version(Windows) {
		static import core.sys.windows.winbase;
		auto wideName = fp.string.utf.utf16(unicodeName).get(fp.dynarray.DynamicArray!wchar.init);
		assert(!wideName.isNull, "the path converts to UTF-16");
		assert(core.sys.windows.winbase.DeleteFileW(wideName.ptr), "Windows finds the file by its UTF-16 name");
		fp.dynarray.free(wideName);
	} else {
		assert(removeFile(unicodeName), "removing through a UTF-8 path succeeds");
	}

	// A refused copy of the path writes nothing; a path short enough for the stack buffer needs no copy to be opened.
	const previous = fp.testing.limitAllocations(0);
	immutable refusedWrite = !writeFile(longName, "x");
	immutable refusedAppend = !writeFile(longName, "x", OpenMode.append);
	immutable refusedRemove = !removeFile(name);
	immutable refusedMap = map(longName).isNull;
	immutable refusedWritableMap = mapForWriting(longName).isNull;
	fp.testing.restoreAllocator(previous);
	assert(refusedWrite, "a write needing a refused path copy fails");
	assert(refusedAppend, "an append needing a refused path copy fails");
	assert(refusedRemove, "a removal needing a refused path copy fails");
	assert(refusedMap, "a mapping needing a refused path copy fails");
	assert(refusedWritableMap, "a writable mapping needing a refused path copy fails");
	auto unchanged = readFile(name);
	assert(fp.string.slice(unchanged.get) == "newer", "a refused removal leaves the file");
	fp.string.free(unchanged.get);
	auto longUnchanged = readFile(longName);
	assert(fp.string.slice(longUnchanged.get) == content[], "refused writes leave the long-named file alone");
	fp.string.free(longUnchanged.get);

	assert(readFile("").isNull, "the empty path names no file");
	assert(readFile("no/such/file").isNull, "a missing file does not read");
	assert(map("no/such/file").isNull, "a missing file does not map");
	assert(!writeFile("", "x"), "the empty path cannot be written");
	assert(!writeFile("no/such/directory/file", "x", OpenMode.append), "a file in a missing directory cannot be created");
	assert(directoryOf("a/b/c") == "a/b", "the directory is everything before the last slash");
	assert(directoryOf("a\\b\\c") == "a\\b", "a backslash separates too");
	assert(directoryOf("plain") is null, "a path without a separator has no directory");
	assert(directoryOf("/root") == "", "a path whose only separator leads it has an empty directory");
	auto joined = joinPath("dir", "file.d").get;
	scope(exit) fp.string.free(joined);
	assert(fp.string.equal(joined, "dir/file.d"), "joining adds a separator");
	auto absoluteJoined = joinPath("dir", "/abs").get;
	scope(exit) fp.string.free(absoluteJoined);
	assert(fp.string.equal(absoluteJoined, "/abs"), "an absolute leaf replaces the base");
	auto separated = joinPath("dir/", "file.d").get;
	scope(exit) fp.string.free(separated);
	assert(fp.string.equal(separated, "dir/file.d"), "a base ending in a separator gets no second one");
}
