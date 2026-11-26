/// Helpers for tests of code built on libfp: an allocator that refuses on demand, so every path that handles a refused allocation can be reached, and temporary files.
///
/// Examples:
/// ---
/// static import fp.dynarray;
/// fp.dynarray.DynamicArray!int list;
/// auto previous = limitAllocations(0);
/// assert(!fp.dynarray.pushBack(list, 1));
/// restoreAllocator(previous);
/// assert(fp.dynarray.pushBack(list, 1));
/// fp.dynarray.free(list);
/// ---
module fp.testing;

static import core.stdc.stdio;
static import fp.dynarray;
static import fp.io;
static import fp.pointer;
static import fp.string;
import fp.string : endsWith, slice;
static import fp.string.utf;
static import std.typecons;


// --- running tests -----------------------------------------------------------

/// Runs every unittest of each module named in `modules`, in order, printing each module's name and test count and each test's index to stderr as it goes, then `<project>: all N tests passed.` to stdout.
/// A failing test aborts through its assert.
/// Returns how many tests ran.
/// It is outside this module's `@nogc nothrow` label, so it runs tests with any attributes.
///
/// Params:
///   modules = Compile-time list of D modules whose `unittest` blocks are executed.
///   project = Project label printed in the final pass summary.
///
/// Returns: Total number of unittests executed.
///
/// Examples:
/// ---
/// // tests/runner.d of a project whose modules are `app.parse` and `app.check`:
/// // extern(C) int main() { cast(void) fp.testing.runTests!("app.parse", "app.check")("app"); return 0; }
/// static assert(__traits(compiles, runTests!("fp.algorithms")("libfp")));
/// ---
size_t runTests(modules...)(const(char)[] project) {
	size_t total = 0;
	static foreach (name; modules) {{
		alias module_ = imported!name;
		alias tests = __traits(getUnitTests, module_);
		cast(void) core.stdc.stdio.fprintf(core.stdc.stdio.stderr, "%s (%d tests)\n", name.ptr, cast(int) tests.length);
		static foreach (i, test; tests) {
			cast(void) core.stdc.stdio.fprintf(core.stdc.stdio.stderr, "  [%d] ", cast(int) i);
			test();
			cast(void) core.stdc.stdio.fprintf(core.stdc.stdio.stderr, "ok\n");
			++total;
		}
	}}
	cast(void) core.stdc.stdio.printf("%.*s: all %d tests passed.\n", cast(int) project.length, project.ptr, cast(int) total);
	return total;
}


@nogc nothrow:


// --- refused allocations -----------------------------------------------------

/// Replaces this thread's `fp.pointer.allocator` so only the next `allowed` allocations succeed and all subsequent ones fail (frees still work), returning the previous allocator to restore with `restoreAllocator`.
/// The count of allocations left is one process-wide variable, so no two threads may ration allocations at once, and another thread that installs the rationed allocator shares this one's count.
///
/// Params:
///   allowed = Number of subsequent allocations to allow before refusing (default 0).
///
/// Returns: Previous `Allocator` function pointer to pass to `restoreAllocator`.
///
/// Examples:
/// ---
/// static import fp.dynarray;
/// auto previous = limitAllocations(1);
/// auto granted = fp.dynarray.create!int(1);
/// assert(!granted.isNull);
/// assert(fp.dynarray.create!int(1).isNull);
/// fp.dynarray.free(granted);
/// restoreAllocator(previous);
/// ---
fp.pointer.Allocator limitAllocations(size_t allowed = 0) {
	assert(fp.pointer.allocator !is &rationedAllocator, "already limited; call restoreAllocator first");
	assert(fp.pointer.allocator !is null, "there is an allocator to ration");

	fp.pointer.Allocator previous = fp.pointer.allocator;
	rationedUnderlying = previous;
	rationedRemaining = allowed;
	fp.pointer.allocator = &rationedAllocator;
	return previous;
}

/// Restores the allocator `limitAllocations` returned.
///
/// Params:
///   previous = Allocator returned by `limitAllocations`.
///
/// Examples:
/// ---
/// static import fp.pointer;
/// auto previous = limitAllocations();
/// restoreAllocator(previous);
/// assert(fp.pointer.allocator is previous);
/// ---
void restoreAllocator(fp.pointer.Allocator previous) {
	assert(previous !is null, "there is an allocator to restore");
	assert(previous !is &rationedAllocator, "the allocator to restore is the one limitAllocations replaced");

	fp.pointer.allocator = previous;
}


/// Counts one acquisition that is not an allocation, such as creating an OS object, against the budget `limitAllocations` set, so allocation-failure tests also cover it.
/// Without a budget in place on this thread it grants every acquisition.
///
/// Returns: `true` if the budget is spent and the caller must fail the acquisition, `false` to go ahead.
///
/// Examples:
/// ---
/// assert(!acquisitionRefused());
/// auto previous = limitAllocations(1);
/// assert(!acquisitionRefused());
/// assert(acquisitionRefused());
/// restoreAllocator(previous);
/// ---
bool acquisitionRefused() {
	if (fp.pointer.allocator !is &rationedAllocator) return false;
	if (rationedRemaining == 0) return true;
	--rationedRemaining;
	return false;
}


// --- temporary files ---------------------------------------------------------

/// The directory for temporary files, as a new `fp.string.String` the caller frees, without a trailing separator: `GetTempPathW`'s on Windows, `/tmp` on WASI, and `TMPDIR` or else `/tmp` elsewhere.
///
/// Returns an empty `String` if Windows cannot name it or an allocation is refused.
///
/// Returns: Newly allocated `String` naming the platform temp directory, or empty on failure.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto directory = temporaryDirectory();
/// assert(!directory.isNull);
/// assert(fp.string.size(directory) > 0);
/// fp.string.free(directory);
/// ---
fp.string.String temporaryDirectory() @trusted {
	version(Windows) {
		static import core.sys.windows.winbase;
		static import core.sys.windows.windef;
		wchar[core.sys.windows.windef.MAX_PATH + 1] buffer;
		immutable size = core.sys.windows.winbase.GetTempPathW(cast(uint) buffer.length, buffer.ptr);
		if (size == 0 || size >= buffer.length) return fp.string.String.init;
		const(wchar)[] path = buffer[0 .. size];
		while (path.length > 1 && (path[$ - 1] == '\\' || path[$ - 1] == '/'))
			path = path[0 .. $ - 1];
		return fp.string.utf.fromUtf16(path).get(fp.string.String.init);
	} else {
		version(WASI) {
			const(char)[] path = "/tmp";
		} else {
			static import core.stdc.stdlib;
			const(char)* variable = core.stdc.stdlib.getenv("TMPDIR");
			immutable bool unset = variable is null || *variable == 0;
			const(char)[] path = unset ? "/tmp" : fp.string.sliceTerminated(variable);
		}
		while (path.length > 1 && path[$ - 1] == '/')
			path = path[0 .. $ - 1];

		assert(path.length > 0, "a directory path is not empty");
		assert(path.length == 1 || path[$ - 1] != '/', "a directory path has no trailing separator");
		return fp.string.clone(path).get(fp.string.String.init);
	}
}

/// Creates an empty file with a unique name in `temporaryDirectory`, and returns its path as a new `fp.string.String`.
/// The caller removes the file, as with `fp.io.removeFile`, and frees the path.
///
/// Returns an empty `String` if the file cannot be created or an allocation is refused, leaving no file behind.
///
/// Returns: Newly allocated `String` path to the created temporary file, or empty on failure.
///
/// Examples:
/// ---
/// static import fp.io;
/// static import fp.string;
/// auto path = temporaryFile();
/// assert(!path.isNull);
/// assert(fp.io.removeFile(fp.string.slice(path)));
/// fp.string.free(path);
/// ---
fp.string.String temporaryFile() @trusted {
	auto directory = temporaryDirectory();
	if (directory.isNull) return fp.string.String.init;
	scope(exit) fp.string.free(directory);

	version(Windows) {
		static import core.sys.windows.winbase;
		static import core.sys.windows.windef;
		auto wideDirectory = fp.string.utf.utf16(directory).get(fp.dynarray.DynamicArray!wchar.init);
		if (wideDirectory.isNull) return fp.string.String.init;
		scope(exit) fp.dynarray.free(wideDirectory);
		wchar[core.sys.windows.windef.MAX_PATH + 1] wide = 0;
		if (core.sys.windows.winbase.GetTempFileNameW(wideDirectory.ptr, "fp"w.ptr, 0, wide.ptr) == 0)
			return fp.string.String.init;
		size_t size = 0;
		while (size < wide.length && wide[size] != 0)
			++size;
		auto path = fp.string.utf.fromUtf16(wide[0 .. size]).get(fp.string.String.init);
		if (path.isNull) cast(void) core.sys.windows.winbase.DeleteFileW(wide.ptr);
		return path;
	} else version(WASI) {
		foreach (attempt; 0 .. maxNameAttempts) {
			std.typecons.Nullable!(fp.string.String) made;
			made = fp.string.joined(directory, "/fp-", temporaryFiles);
			++temporaryFiles;
			if (made.isNull) return fp.string.String.init;
			auto path = made.get;
			core.stdc.stdio.FILE* handle = core.stdc.stdio.fopen(path.ptr, "wbx");
			if (handle !is null) {
				cast(void) core.stdc.stdio.fclose(handle);
				return path;
			}
			fp.string.free(path);
		}
		return fp.string.String.init;
	} else {
		static import core.sys.posix.stdlib;
		static import core.sys.posix.unistd;
		std.typecons.Nullable!(fp.string.String) made;
		made = fp.string.joined(directory, "/fp-XXXXXX");
		if (made.isNull) return fp.string.String.init;
		auto path = made.get;
		immutable descriptor = core.sys.posix.stdlib.mkstemp(path.ptr);
		if (descriptor < 0) {
			fp.string.free(path);
			return fp.string.String.init;
		}
		cast(void) core.sys.posix.unistd.close(descriptor);

		assert(!path.endsWith("XXXXXX"), "mkstemp filled in the unique part of the name");
		return path;
	}
}

/// A temporary file open for reading and writing, as `openScratchFile` makes it; `free` closes and removes it.
struct ScratchFile {
	fp.string.String path; /// The file's path.
	fp.io.Descriptor descriptor; /// A descriptor reading and writing the file, from its start.
	/// Backing C `FILE*` handle for the scratch file.
	core.stdc.stdio.FILE* file;
}

/// Creates a temporary file, as `temporaryFile` does, and opens it for reading and writing.
///
/// Returns null if the file cannot be created or opened or an allocation is refused, leaving no file behind.
///
/// Returns: Open `ScratchFile`, or an empty `Nullable` on creation, open, or allocation failure.
///
/// Examples:
/// ---
/// static import fp.io;
/// auto scratch = openScratchFile();
/// assert(!scratch.isNull);
/// scope(exit) free(scratch.get);
/// char[7] back;
/// assert(fp.io.writeAll(scratch.get.descriptor, "printed"));
/// assert(fp.io.rewind(scratch.get.descriptor));
/// assert(fp.io.readSome(scratch.get.descriptor, back[]) == 7);
/// assert(back == "printed");
/// ---
std.typecons.Nullable!ScratchFile openScratchFile() @trusted {
	ScratchFile scratch;
	scratch.path = temporaryFile();
	if (scratch.path.isNull) return typeof(return).init;
	scratch.file = core.stdc.stdio.fopen(scratch.path.ptr, "w+b");
	if (scratch.file is null) {
		cast(void) fp.io.removeFile(scratch.path.slice);
		fp.string.free(scratch.path);
		return typeof(return).init;
	}
	scratch.descriptor = fp.io.Descriptor(core.stdc.stdio.fileno(scratch.file));

	assert(scratch.descriptor.raw >= 0, "an open stream has a descriptor");
	return typeof(return)(scratch);
}

/// Closes and removes the file `scratch` names, and frees its path, leaving `scratch` empty.
/// A close or removal that fails is ignored, which can leave the file behind; it reports nothing.
///
/// Params:
///   scratch = Scratch file to close, delete, and clear.
///
/// Examples:
/// ---
/// auto scratch = openScratchFile();
/// assert(!scratch.isNull);
/// free(scratch.get);
/// assert(scratch.get.path.isNull);
/// ---
void free(ref ScratchFile scratch) @trusted {
	assert(scratch.file !is null, "the scratch file is open");
	assert(!scratch.path.isNull, "the scratch file has a path");

	cast(void) core.stdc.stdio.fclose(scratch.file);
	cast(void) fp.io.removeFile(scratch.path.slice);
	fp.string.free(scratch.path);
	scratch = ScratchFile.init;
}


// --- private helpers ---------------------------------------------------------

private __gshared fp.pointer.Allocator rationedUnderlying;
private __gshared size_t rationedRemaining;

private void* rationedAllocator(void* pointer, size_t size) {
	assert(rationedUnderlying !is null, "limitAllocations saved the allocator to forward to");
	assert(rationedUnderlying !is &rationedAllocator, "the rationed allocator never forwards to itself");

	// Frees are always forwarded, or a test could not clean up after itself.
	if (size == 0) return rationedUnderlying(pointer, 0);
	if (rationedRemaining == 0) return null;
	--rationedRemaining;
	return rationedUnderlying(pointer, size);
}

version(WASI) {
	private __gshared size_t temporaryFiles;
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	// More allocations than making a temporary file takes, so a loop raising the budget always ends.
	private enum size_t budgetLimit = 64;
}

@system unittest {
	const previous = limitAllocations(2);
	auto first = fp.dynarray.create!int(1);
	auto second = fp.dynarray.create!int(1);
	assert(!first.isNull, "the first granted allocation succeeds");
	assert(!second.isNull, "the second granted allocation succeeds");
	assert(fp.dynarray.create!int(1).isNull, "a third allocation is refused");
	fp.dynarray.free(first);
	assert(fp.dynarray.create!int(1).isNull, "freeing gives no allocation back");
	restoreAllocator(previous);
	assert(fp.pointer.allocator is previous, "restoring puts the previous allocator back");
	fp.dynarray.free(second);

	// An acquisition and an allocation draw on one budget.
	assert(!acquisitionRefused(), "without a budget every acquisition is granted");
	const budget = limitAllocations(1);
	immutable acquired = !acquisitionRefused();
	const allocated = fp.pointer.allocate!int(1);
	immutable refusedAfter = acquisitionRefused();
	restoreAllocator(budget);
	assert(acquired, "the first acquisition takes the one allowed");
	assert(allocated is null, "the allocation after it is refused");
	assert(refusedAfter, "a spent budget refuses acquisitions");
}

unittest { // temporary files are new, empty and distinct, inside a directory without a trailing separator; scratch files print into one
	auto directory = temporaryDirectory();
	assert(!directory.isNull, "the temporary directory is named");
	scope(exit) fp.string.free(directory);
	immutable last = fp.string.slice(directory)[$ - 1];
	assert(last != '/', "the directory has no trailing slash");
	assert(last != '\\', "the directory has no trailing backslash");
	version(Windows) {} else version(WASI) {} else {
		// TMPDIR's trailing slashes are dropped; its old value is copied, since setenv may free it.
		static import core.stdc.stdlib;
		static import core.sys.posix.stdlib;
		const(char)* before = core.stdc.stdlib.getenv("TMPDIR");
		auto savedDirectory = fp.string.clone(before is null ? "" : fp.string.sliceTerminated(before));
		assert(!savedDirectory.isNull, "the old TMPDIR is copied");
		scope(exit) fp.string.free(savedDirectory.get);
		assert(core.sys.posix.stdlib.setenv("TMPDIR", "/tmp//", 1) == 0, "setting TMPDIR succeeds");
		auto trimmed = temporaryDirectory();
		immutable restored = before is null ? core.sys.posix.stdlib.unsetenv("TMPDIR") : core.sys.posix.stdlib.setenv("TMPDIR", savedDirectory.get.ptr, 1);
		assert(restored == 0, "restoring TMPDIR succeeds");
		scope(exit) fp.string.free(trimmed);
		assert(fp.string.slice(trimmed) == "/tmp", "trailing slashes are dropped from TMPDIR");
	}

	auto first = temporaryFile();
	auto second = temporaryFile();
	assert(!first.isNull, "a temporary file is made");
	assert(!second.isNull, "a second temporary file is made");
	assert(!fp.string.equal(first, second), "each temporary file has its own name");
	assert(fp.string.slice(first)[0 .. fp.string.size(directory)] == fp.string.slice(directory), "temporary files are made in the temporary directory");
	const empty = fp.io.readFile(fp.string.slice(first));
	assert(!empty.isNull, "a new temporary file reads");
	assert(empty.get.isNull, "a new temporary file is empty");
	assert(fp.io.removeFile(fp.string.slice(first)), "the first temporary file is removed");
	assert(fp.io.removeFile(fp.string.slice(second)), "the second temporary file is removed");
	fp.string.free(first);
	fp.string.free(second);

	auto scratch = openScratchFile();
	assert(!scratch.isNull, "a scratch file opens");
	auto scratchPath = fp.string.clone(scratch.get.path).get;
	scope(exit) fp.string.free(scratchPath);
	assert(fp.io.writeAll(scratch.get.descriptor, "printed"));
	auto printed = fp.io.readFile(fp.string.slice(scratchPath));
	assert(!printed.isNull && fp.string.equal(printed.get, "printed"));
	fp.string.free(printed.get);
	free(scratch.get);
	assert(scratch.get.path.isNull, "freeing a scratch file empties it");
	assert(fp.io.readFile(fp.string.slice(scratchPath)).isNull, "freeing a scratch file removes it");
	const refused = limitAllocations(0);
	immutable refusedScratch = openScratchFile().isNull;
	restoreAllocator(refused);
	assert(refusedScratch, "a scratch file whose name is refused is not made");

	// A scratch file made but then not openable is removed.
	// Masking the owner's write bit lets mkstemp create it but denies writing.
	version(WASI) {} else version(Posix) {
		static import core.sys.posix.sys.stat;
		static import core.sys.posix.unistd;
		if (core.sys.posix.unistd.geteuid() != 0) {
			immutable previousMask = core.sys.posix.sys.stat.umask(core.sys.posix.sys.stat.S_IWUSR);
			immutable denied = openScratchFile().isNull;
			cast(void) core.sys.posix.sys.stat.umask(previousMask);
			assert(denied, "a scratch file that cannot be opened for writing is not returned");
		}
	}

	bool madeOnce = false;
	foreach (budget; 0 .. budgetLimit) {
		const previous = limitAllocations(budget);
		auto rationed = temporaryFile();
		restoreAllocator(previous);
		if (rationed.isNull) continue;
		assert(fp.io.removeFile(fp.string.slice(rationed)), "a granted temporary file exists to remove");
		fp.string.free(rationed);
		madeOnce = true;
		break;
	}
	assert(madeOnce, "some budget let a temporary file be made");

	// A directory that does not exist holds no file.
	version(Posix) {
		version(WASI) {} else {
			static import core.stdc.stdlib;
			static import core.sys.posix.stdlib;
			const(char)* saved = core.stdc.stdlib.getenv("TMPDIR");
			auto kept = saved is null ? fp.string.String.init : fp.string.clone(fp.string.sliceTerminated(saved)).get(fp.string.String.init);
			scope(exit) fp.string.free(kept);
			assert(saved is null || !kept.isNull, "TMPDIR's value is saved");
			assert(core.sys.posix.stdlib.setenv("TMPDIR", "/nonexistent-fp-directory", 1) == 0, "TMPDIR is pointed at a missing directory");
			assert(temporaryFile().isNull, "no temporary file is made in a missing directory");
			assert(openScratchFile().isNull, "no scratch file is made in a missing directory");
			immutable restoredDirectory = kept.isNull ? core.sys.posix.stdlib.unsetenv("TMPDIR") : core.sys.posix.stdlib.setenv("TMPDIR", kept.ptr, 1);
			assert(restoredDirectory == 0, "TMPDIR is put back");
		}
	}
}
