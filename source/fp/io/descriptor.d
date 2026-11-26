/// Raw file descriptors, pipes, and memory-mapped descriptors: `Descriptor`, `OpenMode`, `openFile`, `readSome`, `writeSome`, `writeAll`, `rewind`, `close`, `Pipe`, `createPipe`, `MappedFile`, `WritableMappedFile`, `map`, `mapForWriting`, `sync`, and `free`.
///
/// Examples:
/// ---
/// auto descriptor = openFile("dub.json");
/// assert(!descriptor.isNull);
/// assert(close(descriptor.get));
/// ---
module fp.io.descriptor;

static import core.stdc.errno;
static import core.stdc.stdio;
static import fp.dynarray;
static import fp.string;
import fp.string : size;
static import fp.string.utf;
static import std.typecons;

version(Windows) {} else static import core.sys.posix.unistd;

// WASI's mmap only emulates a mapping by reading the file, which the fallback here does without an extra library.
version(WASI) {} else version(Posix) {
	version = memoryMapping;
	version = posixMapping;
} else version(Windows) {
	version = memoryMapping;
	version = windowsMapping;
}

@nogc nothrow:


// --- public types and constants ----------------------------------------------

/// A handle to an open file descriptor, such as one from `openFile`, `createPipe`, or `fp.io.Console`.
/// A default-initialized `Descriptor` is invalid (`raw == -1`).
struct Descriptor {
	int raw = -1; /// The underlying OS or C runtime descriptor, or -1 when invalid.
}

/// How `openFile` and `writeFile` open a file.
enum OpenMode {
	read, /// Existing file, for reading.
	replace, /// Creates the file or replaces its contents, for writing.
	append, /// Creates the file or appends to its end, for writing.
	readWrite, /// Creates the file or opens it as it is, for reading and writing.
	update, /// Existing file, for reading and writing, without creating one.
}

/// The two ends of a pipe, as `createPipe` opens them: what is written to `writing` is read from `reading`.
struct Pipe {
	Descriptor reading; /// The descriptor to read from.
	Descriptor writing; /// The descriptor to write to.
}

/// A file mapped into memory read-only, released by `free`.
/// Where memory mapping is unavailable, as on WASI, the file is read into memory instead, which a reader cannot tell apart.
struct MappedFile {
	const(char)[] bytes; /// The file's contents; null for an empty file.
	/// Whether `bytes` is an fp string read into memory rather than a mapping.
	bool read;
}

/// A file mapped into memory for reading and writing, released by `free`.
/// Where memory mapping is unavailable, as on WASI, the file is read into memory instead, and what is written reaches the file only through `sync` or `free`.
struct WritableMappedFile {
	char[] bytes; /// The file's contents, whose changes are written to it; null for an empty file.
	/// Open file descriptor `sync` and `free` write `bytes` back to when read rather than mapped.
	Descriptor descriptor;
	/// Whether `free` closes `descriptor`.
	bool closeOnFree;
	/// Duplicated Windows handle that `sync` flushes to disk.
	version(windowsMapping) void* file;
}

/// The most bytes `readAll`, and so `fp.io.file.readFile` and the read-in fallback of `map`, reads from one descriptor; more is a failure rather than unbounded growth.
///
/// Examples:
/// ---
/// static assert(maxReadBytes >= 1 << 30);
/// ---
enum size_t maxReadBytes = size_t.sizeof == 4 ? size_t(1) << 30 : size_t(1) << 36;

/// How many times `readSome` and `writeSome` retry a call a signal interrupted before reporting failure.
///
/// Examples:
/// ---
/// static assert(maxInterruptions > 0);
/// ---
enum size_t maxInterruptions = 1024;


// --- descriptors -------------------------------------------------------------

/// Opens the file at `path` as a descriptor, closed with `close`; on Windows it is a C runtime descriptor in binary mode.
///
/// Returns an empty `Nullable` if the file cannot be opened, the path's copy is refused, or, on Windows, `path` is not valid UTF-8 and so has no UTF-16 form.
///
/// Params:
///   path = File system path.
///   mode = Open mode (`read`, `replace`, `append`, `readWrite`, or `update`).
///
/// Returns: Open `Descriptor`, or an empty `Nullable` if opening or path copy failed.
///
/// Examples:
/// ---
/// auto descriptor = openFile("dub.json");
/// assert(!descriptor.isNull);
/// assert(close(descriptor.get));
/// assert(openFile("no/such/file").isNull);
/// ---
std.typecons.Nullable!Descriptor openFile(const(char)[] path, OpenMode mode = OpenMode.read) @trusted {
	assert(path.ptr !is null || path.size == 0, "a non-empty path has a non-null pointer");

	version(Windows) {
		auto name = fp.string.utf.utf16(path).get(fp.dynarray.DynamicArray!wchar.init);
		if (name.isNull) return typeof(return).init;
		scope(exit) fp.dynarray.free(name);
		immutable descriptor = _wopen(name.ptr, openFlags(mode), windowsReadWritePermission);
	} else {
		static import core.sys.posix.fcntl;
		char[pathStackBytes] small;
		fp.string.String copy;
		scope(exit) fp.string.free(copy);
		char* name = fp.string.terminatedCopy(path, small[], copy);
		if (name is null) return typeof(return).init;
		immutable descriptor = core.sys.posix.fcntl.open(name, openFlags(mode), posixReadWritePermission);
	}

	if (descriptor < 0) return typeof(return).init;
	return typeof(return)(Descriptor(descriptor));
}

/// Reads up to `into.size` bytes from the open descriptor `descriptor` into `into`, in one read, and returns how many: 0 once the stream has ended, or when `into` is empty.
/// It retries a read a signal interrupts, up to `maxInterruptions` times.
/// On Windows `descriptor` is a C runtime descriptor, which this leaves in binary mode, so the runtime neither adds nor drops carriage returns.
///
/// Returns -1 if `descriptor` is not open for reading, the read fails, or it was interrupted `maxInterruptions` times running; `into` may then have changed.
///
/// Params:
///   descriptor = File descriptor.
///   into = Buffer receiving up to `into.length` bytes.
///
/// Returns: Bytes read (0 on EOF or empty buffer), or `-1` on error.
///
/// Examples:
/// ---
/// char[16] buffer;
/// assert(readSome(Descriptor.init, buffer[]) == -1);
/// ---
ptrdiff_t readSome(Descriptor descriptor, char[] into) @trusted {
	assert(into.ptr !is null || into.size == 0, "a non-empty buffer has a non-null pointer");

	foreach (attempt; 0 .. maxInterruptions) {
		version(Windows) {
			immutable uint wanted = into.size < int.max ? cast(uint) into.size : int.max;
			immutable got = guarded(descriptor.raw, () => _read(descriptor.raw, into.ptr, wanted));
		} else {
			immutable got = core.sys.posix.unistd.read(descriptor.raw, into.ptr, into.size);
		}

		assert(got < 0 || got <= into.size, "a read takes no more than the buffer holds");
		if (got >= 0 || core.stdc.errno.errno != core.stdc.errno.EINTR) return got;
	}
	return -1;
}

/// Writes up to all of `bytes` to the open descriptor `descriptor`, in one write, and returns how many it took.
/// It retries a write a signal interrupts, up to `maxInterruptions` times.
/// On Windows `descriptor` is a C runtime descriptor, which this leaves in binary mode, as `readSome` does.
///
/// Returns -1 if `descriptor` is not open for writing, the write fails, or it was interrupted `maxInterruptions` times running.
///
/// Params:
///   descriptor = File descriptor.
///   bytes = Bytes to write.
///
/// Returns: Bytes written (0 if empty), or `-1` on error.
///
/// Examples:
/// ---
/// assert(writeSome(Descriptor.init, "text") == -1);
/// ---
ptrdiff_t writeSome(Descriptor descriptor, const(char)[] bytes) @trusted {
	assert(bytes.ptr !is null || bytes.size == 0, "a non-empty slice has a non-null pointer");

	foreach (attempt; 0 .. maxInterruptions) {
		version(Windows) {
			immutable uint offered = bytes.size < int.max ? cast(uint) bytes.size : int.max;
			immutable wrote = guarded(descriptor.raw, () => _write(descriptor.raw, bytes.ptr, offered));
		} else {
			immutable wrote = core.sys.posix.unistd.write(descriptor.raw, bytes.ptr, bytes.size);
		}

		assert(wrote < 0 || wrote <= bytes.size, "a write takes no more than it was given");
		if (wrote >= 0 || core.stdc.errno.errno != core.stdc.errno.EINTR) return wrote;
	}
	return -1;
}

/// Writes all of `bytes` to the open descriptor `descriptor`, in as many writes as it takes, as `writeSome` does each.
/// Writing nothing always succeeds.
///
/// Returns false if a write fails or takes nothing, perhaps after some of `bytes` were written.
///
/// Params:
///   descriptor = File descriptor.
///   bytes = Bytes to write completely.
///
/// Returns: True if all bytes were written, or false on write error.
///
/// Examples:
/// ---
/// assert(!writeAll(Descriptor.init, "text"));
/// assert(writeAll(Descriptor.init, ""));
/// ---
bool writeAll(Descriptor descriptor, const(char)[] bytes) {
	while (bytes.size) {
		immutable before = bytes.size;
		immutable wrote = writeSome(descriptor, bytes);
		if (wrote <= 0) return false;
		bytes = bytes[wrote .. $];
		assert(bytes.size < before, "each write takes at least one byte");
	}

	assert(bytes.size == 0, "every byte was written");
	return true;
}

/// Moves the open descriptor `descriptor` back to the start of its file, so what was written through it can be read back.
///
/// Returns false if `descriptor` is not open or cannot move, as a pipe or terminal cannot, leaving where it reads as it was.
///
/// Params:
///   descriptor = File descriptor.
///
/// Returns: True if the file offset was reset to 0, or false if unseekable or closed.
///
/// Examples:
/// ---
/// assert(!rewind(Descriptor.init));
/// ---
bool rewind(Descriptor descriptor) @trusted {
	version(Windows) {
		return guarded(descriptor.raw, () => _lseek(descriptor.raw, 0, core.stdc.stdio.SEEK_SET)) == 0;
	} else version(WASI) {
		return lseek(descriptor.raw, 0, core.stdc.stdio.SEEK_SET) == 0;
	} else {
		return core.sys.posix.unistd.lseek(descriptor.raw, 0, core.stdc.stdio.SEEK_SET) == 0;
	}
}

/// Closes the open descriptor `descriptor`.
///
/// Returns false if `descriptor` was not open or closing it failed; it is not open afterwards either way.
///
/// Params:
///   descriptor = File descriptor.
///
/// Returns: True if the descriptor was open and closed cleanly, or false otherwise.
///
/// Examples:
/// ---
/// assert(!close(Descriptor.init));
/// ---
bool close(Descriptor descriptor) @trusted {
	version(Windows) {
		return guarded(descriptor.raw, () => _close(descriptor.raw)) == 0;
	} else {
		return core.sys.posix.unistd.close(descriptor.raw) == 0;
	}
}

/// Opens a pipe, both of whose ends the caller closes with `close`; on Windows they are C runtime descriptors in binary mode, with a 64 KiB buffer.
///
/// Returns an empty `Nullable` if the system refused, as it does when the process has too many descriptors open, and always on WASI, which has no pipes.
///
/// Returns: Open `Pipe` pair, or an empty `Nullable` on OS refusal or WASI.
///
/// Examples:
/// ---
/// version(WASI) {} else {
/// 	auto pipe = createPipe().get;
/// 	char[2] read;
/// 	assert(writeAll(pipe.writing, "hi"));
/// 	assert(readSome(pipe.reading, read[]) == 2);
/// 	assert(read == "hi");
/// 	assert(close(pipe.writing));
/// 	assert(readSome(pipe.reading, read[]) == 0);
/// 	assert(close(pipe.reading));
/// }
/// ---
std.typecons.Nullable!Pipe createPipe() @trusted {
	int[2] descriptors;
	version(WASI) {
		return typeof(return).init;
	} else {
		version(Windows) {
			immutable made = _pipe(descriptors.ptr, chunkBytes, binaryMode) == 0;
		} else {
			immutable made = core.sys.posix.unistd.pipe(descriptors) == 0;
		}
		if (!made) return typeof(return).init;

		assert(descriptors[0] >= 0, "the reading end is a descriptor");
		assert(descriptors[1] >= 0, "the writing end is a descriptor");
		assert(descriptors[0] != descriptors[1], "the two ends are different descriptors");
		return typeof(return)(Pipe(Descriptor(descriptors[0]), Descriptor(descriptors[1])));
	}
}


// --- mapping -----------------------------------------------------------------

/// Maps the open regular file `descriptor` into memory read-only.
/// The mapping does not keep `descriptor`, so the caller may close it once mapped.
/// Writes to the file while it is mapped may show through `bytes`.
/// On POSIX, truncating it makes reading past its new end raise `SIGBUS`; on Windows, a write that would truncate it, such as `writeFile`, fails while it is mapped.
///
/// Returns null if `descriptor` is not open, not a regular file, or cannot be measured, read or mapped, or an allocation is refused.
///
/// Params:
///   descriptor = File descriptor.
///
/// Returns: Read-only `MappedFile`, or an empty `Nullable` on failure.
///
/// Examples:
/// ---
/// auto descriptor = openFile("dub.json");
/// assert(!descriptor.isNull);
/// auto mapped = map(descriptor.get);
/// assert(close(descriptor.get));
/// assert(!mapped.isNull);
/// assert(mapped.get.bytes.length > 0);
/// free(mapped.get);
/// assert(map(Descriptor.init).isNull);
/// ---
std.typecons.Nullable!MappedFile map(Descriptor descriptor) @trusted {
	version(posixMapping) {
		static import core.sys.posix.sys.mman;
		const mapped = mapWith(descriptor, core.sys.posix.sys.mman.PROT_READ, core.sys.posix.sys.mman.MAP_PRIVATE);
	} else version(windowsMapping) {
		static import core.sys.windows.winbase;
		static import core.sys.windows.winnt;
		const mapped = mapWith(descriptor, core.sys.windows.winnt.PAGE_READONLY, core.sys.windows.winbase.FILE_MAP_READ, FileHandle.release);
	}
	version(memoryMapping) {
		if (mapped.isNull) return typeof(return).init;

		assert(mapped.get.bytes.ptr !is null || mapped.get.bytes.size == 0, "a non-empty mapping has an address");
		return typeof(return)(MappedFile(bytes: mapped.get.bytes));
	} else {
		if (!rewind(descriptor)) return typeof(return).init;
		const text = readAll(descriptor);
		if (text.isNull) return typeof(return).init;

		assert(fp.string.validateInvariants(text.get), "the contents read in are a well-formed string");
		return typeof(return)(MappedFile(bytes: fp.string.slice(text.get), read: true));
	}
}

/// Releases what `map` mapped, leaving `file` empty.
///
/// Params:
///   file = Mapped file to unmap and clear.
///
/// Examples:
/// ---
/// auto descriptor = openFile("dub.json").get;
/// auto file = map(descriptor);
/// assert(close(descriptor));
/// assert(!file.isNull);
/// free(file.get);
/// assert(file.get.bytes is null);
/// ---
void free(ref MappedFile file) @trusted {
	assert(validateInvariants(file), "free needs a valid file");

	if (file.read) {
		fp.string.free(fp.string.String(cast(char*) file.bytes.ptr));
	} else if (file.bytes.size) {
		version(posixMapping) {
			static import core.sys.posix.sys.mman;
			cast(void) core.sys.posix.sys.mman.munmap(cast(void*) file.bytes.ptr, file.bytes.size);
		} else version(windowsMapping) {
			static import core.sys.windows.winbase;
			cast(void) core.sys.windows.winbase.UnmapViewOfFile(file.bytes.ptr);
		}
	}
	file = MappedFile.init;

	assert(validateInvariants(file), "free leaves the file valid");
}

/// Maps the open regular file `descriptor` into memory for reading and writing.
/// The mapping is shared, so other readers of the file see what is written to it, and it has the file's size, so it cannot grow the file.
/// Where memory mapping is available the caller may close `descriptor` once mapped; where the file is read into memory instead, `descriptor` must stay open until `free`.
///
/// Returns null if `descriptor` is not open for reading and writing, not a regular file, or cannot be measured, read or mapped, or an allocation is refused.
///
/// Params:
///   descriptor = File descriptor.
///
/// Returns: `WritableMappedFile` over the file's bytes, or an empty `Nullable` on failure.
///
/// Examples:
/// ---
/// assert(mapForWriting(Descriptor.init).isNull);
/// ---
std.typecons.Nullable!WritableMappedFile mapForWriting(Descriptor descriptor) @trusted {
	version(posixMapping) {
		static import core.sys.posix.sys.mman;
		return mapWith(descriptor, core.sys.posix.sys.mman.PROT_READ | core.sys.posix.sys.mman.PROT_WRITE, core.sys.posix.sys.mman.MAP_SHARED);
	} else version(windowsMapping) {
		static import core.sys.windows.winbase;
		static import core.sys.windows.winnt;
		return mapWith(descriptor, core.sys.windows.winnt.PAGE_READWRITE, core.sys.windows.winbase.FILE_MAP_WRITE, FileHandle.keep);
	} else {
		if (!rewind(descriptor)) return typeof(return).init;
		std.typecons.Nullable!(fp.string.String) text;
		text = readAll(descriptor);
		if (text.isNull) return typeof(return).init;
		return typeof(return)(WritableMappedFile(bytes: fp.string.slice(text.get), descriptor: descriptor));
	}
}

/// Writes what was changed in `file` to the file it maps, waiting until it is written.
///
/// Returns false if it could not be written, leaving `file` mapped as it was; where the file was read rather than mapped, the file may then hold part of `file.bytes`, or nothing.
///
/// Params:
///   file = Writable mapped file to flush to disk.
///
/// Returns: True if changes were synced to disk, or false on I/O failure.
///
/// Examples:
/// ---
/// WritableMappedFile empty;
/// assert(sync(empty));
/// ---
bool sync(ref WritableMappedFile file) @trusted {
	assert(validateInvariants(file), "sync needs a valid file");

	if (file.descriptor.raw >= 0) return rewind(file.descriptor) && writeAll(file.descriptor, file.bytes);
	if (file.bytes.size == 0) return true;
	version(posixMapping) {
		static import core.sys.posix.sys.mman;
		return core.sys.posix.sys.mman.msync(file.bytes.ptr, file.bytes.size, core.sys.posix.sys.mman.MS_SYNC) == 0;
	} else version(windowsMapping) {
		static import core.sys.windows.winbase;
		if (!core.sys.windows.winbase.FlushViewOfFile(file.bytes.ptr, file.bytes.size)) return false;
		return core.sys.windows.winbase.FlushFileBuffers(file.file) != 0;
	} else {
		return true;
	}
}

/// Releases what `mapForWriting` mapped, leaving `file` empty.
/// Where the file was read rather than mapped, it is first written back.
///
/// Returns false if that write failed, in which case the file may hold part of `file.bytes`, or nothing; `file` is released either way.
///
/// Params:
///   file = Writable mapped file to flush (if buffered) and release.
///
/// Returns: True if unmapping (and any write-back) succeeded, or false on error.
///
/// Examples:
/// ---
/// WritableMappedFile empty;
/// assert(free(empty));
/// assert(empty.bytes is null);
/// ---
bool free(ref WritableMappedFile file) @trusted {
	assert(validateInvariants(file), "free needs a valid file");

	bool wrote = true;
	if (file.descriptor.raw >= 0) {
		wrote = rewind(file.descriptor) && writeAll(file.descriptor, file.bytes);
		fp.string.free(fp.string.String(file.bytes.ptr));
		if (file.closeOnFree) wrote &= close(file.descriptor);
	} else if (file.bytes.size) {
		version(posixMapping) {
			static import core.sys.posix.sys.mman;
			cast(void) core.sys.posix.sys.mman.munmap(file.bytes.ptr, file.bytes.size);
		} else version(windowsMapping) {
			static import core.sys.windows.winbase;
			cast(void) core.sys.windows.winbase.UnmapViewOfFile(file.bytes.ptr);
			cast(void) core.sys.windows.winbase.CloseHandle(file.file);
		}
	}
	file = WritableMappedFile.init;

	assert(validateInvariants(file), "free leaves the file valid");
	return wrote;
}

/// Whether `file` holds a consistent mapping slice and, when read into memory, a valid `fp.string.String`.
///
/// Params:
///   file = Mapped file to validate.
///
/// Returns: True if all mapped file invariants hold.
///
/// Examples:
/// ---
/// assert(validateInvariants(MappedFile.init));
/// ---
bool validateInvariants(const MappedFile file) @trusted {
	if (file.bytes.ptr is null && file.bytes.size != 0) return false;
	return !file.read || fp.string.validateInvariants(fp.string.String(cast(char*) file.bytes.ptr));
}

/// Whether `file` holds a consistent writable mapping slice and descriptor state.
///
/// Params:
///   file = Writable mapped file to validate.
///
/// Returns: True if all writable mapped file invariants hold.
///
/// Examples:
/// ---
/// assert(validateInvariants(WritableMappedFile.init));
/// ---
bool validateInvariants(const WritableMappedFile file) @trusted {
	if (file.bytes.ptr is null && file.bytes.size != 0) return false;
	if (file.closeOnFree && file.descriptor.raw < 0) return false;
	return file.descriptor.raw < 0 || fp.string.validateInvariants(fp.string.String(cast(char*) file.bytes.ptr));
}


// --- package helpers ---------------------------------------------------------

version(memoryMapping) {
	/// Whether this platform maps files into virtual memory rather than reading them in place.
	package(fp.io) enum bool usesMemoryMapping = true;
} else {
	package(fp.io) enum bool usesMemoryMapping = false;
}

/// Reads everything remaining in `descriptor` into a new `fp.string.String`.
/// Returns null if a read fails, an allocation is refused, or the stream holds more than `maxReadBytes`.
package(fp.io) std.typecons.Nullable!(fp.string.String) readAll(Descriptor descriptor) @trusted {
	immutable known = knownSize(descriptor);
	if (known > maxReadBytes) return typeof(return).init;
	// One byte past a known size lets the read that finds the end land without growing.
	immutable chunk = known > 0 ? known + 1 : chunkBytes;

	fp.dynarray.DynamicArray!char out_;
	size_t used = 0;
	while (used <= maxReadBytes) {
		if (used == fp.dynarray.size(out_)) {
			const grown = used == 0 ? fp.dynarray.growToSize(out_, chunk) : fp.dynarray.grow(out_, chunk);
			if (grown is null) break;
		}
		immutable got = readSome(descriptor, out_.ptr[used .. fp.dynarray.size(out_)]);
		if (got < 0) break;
		if (got == 0) return typeof(return)(finishRead(out_, used));
		used += cast(size_t) got;
	}
	fp.dynarray.free(out_);
	return typeof(return).init;
}

version(Windows) {
	/// Resolves `descriptor` to its Windows handle without triggering UCRT's invalid-parameter abort.
	package(fp.io) void* osHandle(Descriptor descriptor) @trusted {
		auto previous = _set_thread_local_invalid_parameter_handler(&ignoreInvalidParameter);
		scope(exit) cast(void) _set_thread_local_invalid_parameter_handler(previous);
		return cast(void*) _get_osfhandle(descriptor.raw);
	}
}


// --- helpers -----------------------------------------------------------------

// The bytes a path may take, with its terminator, to be copied to the stack rather than the heap for the OS.
private enum size_t pathStackBytes = 256;

// The chunk `readAll` grows by when it cannot learn a size, and the pipe buffer Windows is asked for.
private enum uint chunkBytes = 65_536;

// Read and write for owner, group and others (0o666), which the process's umask narrows.
private enum int posixReadWritePermission = 0x1B6;

// Whether `mapWith` keeps the file handle for `sync`, or releases it once mapped.
private enum FileHandle : ubyte {
	release,
	keep,
}

// The size of the regular file `descriptor` names, or 0 if it is not one or cannot be measured.
private size_t knownSize(Descriptor descriptor) @trusted {
	version(Windows) {
		static import core.sys.windows.winbase;
		static import core.sys.windows.winnt;
		long length;
		if (!core.sys.windows.winbase.GetFileSizeEx(osHandle(descriptor), cast(core.sys.windows.winnt.LARGE_INTEGER*) &length)) return 0;
		if (length <= 0 || cast(ulong) length >= size_t.max) return 0;
		return cast(size_t) length;
	} else {
		static import core.sys.posix.sys.stat;
		core.sys.posix.sys.stat.stat_t status;
		if (core.sys.posix.sys.stat.fstat(descriptor.raw, &status) != 0) return 0;
		if (!core.sys.posix.sys.stat.S_ISREG(status.st_mode)) return 0;
		if (status.st_size <= 0 || cast(ulong) status.st_size >= size_t.max) return 0;
		return cast(size_t) status.st_size;
	}
}

// Cuts `out_` to the `used` bytes read and makes it a string, null for an empty read.
private fp.string.String finishRead(ref fp.dynarray.DynamicArray!char out_, size_t used) @trusted {
	cast(void) fp.dynarray.removeLast(out_, fp.dynarray.size(out_) - used);
	if (used == 0) {
		fp.dynarray.free(out_);
		return fp.string.String.init;
	}
	out_.ptr[used] = '\0';

	assert(fp.dynarray.size(out_) == used, "the string holds exactly the bytes read");
	return fp.string.String(out_.ptr);
}

version(Windows) {
	// The C runtime's open flags and permission bits, which druntime does not name.
	private enum int windowsWriteOnly = 0x0001;
	private enum int windowsReadWrite = 0x0002;
	private enum int windowsAppend = 0x0008;
	private enum int windowsCreate = 0x0100;
	private enum int windowsTruncate = 0x0200;
	private enum int windowsReadWritePermission = 0x0180;

	private int openFlags(OpenMode mode) {
		final switch (mode) {
			case OpenMode.read: return binaryMode;
			case OpenMode.replace: return binaryMode | windowsWriteOnly | windowsCreate | windowsTruncate;
			case OpenMode.append: return binaryMode | windowsWriteOnly | windowsCreate | windowsAppend;
			case OpenMode.readWrite: return binaryMode | windowsReadWrite | windowsCreate;
			case OpenMode.update: return binaryMode | windowsReadWrite;
		}
	}
} else {
	private int openFlags(OpenMode mode) {
		static import core.sys.posix.fcntl;
		final switch (mode) {
			case OpenMode.read: return core.sys.posix.fcntl.O_RDONLY;
			case OpenMode.replace: return core.sys.posix.fcntl.O_WRONLY | core.sys.posix.fcntl.O_CREAT | core.sys.posix.fcntl.O_TRUNC;
			case OpenMode.append: return core.sys.posix.fcntl.O_WRONLY | core.sys.posix.fcntl.O_CREAT | core.sys.posix.fcntl.O_APPEND;
			case OpenMode.readWrite: return core.sys.posix.fcntl.O_RDWR | core.sys.posix.fcntl.O_CREAT;
			case OpenMode.update: return core.sys.posix.fcntl.O_RDWR;
		}
	}
}

version(posixMapping) {
	// The mapping of `descriptor`'s regular file, or null if it is not one, cannot be measured, or cannot be mapped.
	private std.typecons.Nullable!WritableMappedFile mapWith(Descriptor descriptor, int protection, int flags) @trusted {
		static import core.sys.posix.sys.mman;
		static import core.sys.posix.sys.stat;
		core.sys.posix.sys.stat.stat_t status;
		if (core.sys.posix.sys.stat.fstat(descriptor.raw, &status) != 0) return typeof(return).init;
		if (!core.sys.posix.sys.stat.S_ISREG(status.st_mode)) return typeof(return).init;
		if (status.st_size == 0) return typeof(return)(WritableMappedFile.init);
		assert(status.st_size > 0, "a regular file's size is not negative");
		if (cast(ulong) status.st_size > size_t.max) return typeof(return).init;
		void* address = core.sys.posix.sys.mman.mmap(null, cast(size_t) status.st_size, protection, flags, descriptor.raw, 0);
		if (address == core.sys.posix.sys.mman.MAP_FAILED) return typeof(return).init;

		assert(address !is null, "pointer must not be null");
		return typeof(return)(WritableMappedFile((cast(char*) address)[0 .. cast(size_t) status.st_size]));
	}
}

version(windowsMapping) {
	// The mapping of `descriptor`'s file, keeping a duplicate of its handle if asked, or null if it cannot be measured or mapped.
	private std.typecons.Nullable!WritableMappedFile mapWith(Descriptor descriptor, uint protection, uint view, FileHandle handle) @trusted {
		static import core.sys.windows.winbase;
		static import core.sys.windows.winnt;
		void* file = osHandle(descriptor);
		if (file == core.sys.windows.winbase.INVALID_HANDLE_VALUE) return typeof(return).init;
		long length;
		if (!core.sys.windows.winbase.GetFileSizeEx(file, cast(core.sys.windows.winnt.LARGE_INTEGER*) &length)) return typeof(return).init;
		if (cast(ulong) length > size_t.max) return typeof(return).init;
		if (length == 0) return typeof(return)(WritableMappedFile.init);
		void* mapping = core.sys.windows.winbase.CreateFileMappingW(file, null, protection, 0, 0, null);
		if (mapping is null) return typeof(return).init;
		scope(exit) cast(void) core.sys.windows.winbase.CloseHandle(mapping);
		void* address = core.sys.windows.winbase.MapViewOfFile(mapping, view, 0, 0, cast(size_t) length);
		if (address is null) return typeof(return).init;
		WritableMappedFile mapped;
		mapped.bytes = (cast(char*) address)[0 .. cast(size_t) length];
		if (handle == FileHandle.keep) {
			void* process = core.sys.windows.winbase.GetCurrentProcess();
			if (!core.sys.windows.winbase.DuplicateHandle(process, file, process, &mapped.file, 0, 0, core.sys.windows.winnt.DUPLICATE_SAME_ACCESS)) {
				cast(void) core.sys.windows.winbase.UnmapViewOfFile(address);
				return typeof(return).init;
			}
		}
		return typeof(return)(mapped);
	}
}

version(Windows) {
	// The C runtime's descriptor I/O, which druntime does not declare.
	private extern(C) {
		int _lseek(int descriptor, int offset, int origin);
		int _wopen(const(wchar)* path, int flags, int mode);
		int _read(int descriptor, void* into, uint size);
		int _write(int descriptor, const(void)* from, uint size);
		int _setmode(int descriptor, int mode);
		int _pipe(int* descriptors, uint size, int mode);
		int _close(int descriptor);
		ptrdiff_t _get_osfhandle(int descriptor);
		alias InvalidParameterHandler = void function(const(wchar)*, const(wchar)*, const(wchar)*, uint, size_t) @nogc nothrow;
		InvalidParameterHandler _set_thread_local_invalid_parameter_handler(InvalidParameterHandler handler);
	}

	private enum int binaryMode = 0x8000;

	// The runtime ends the process on a bad descriptor unless a handler for it returns, which makes the call fail instead.
	private extern(C) void ignoreInvalidParameter(const(wchar)*, const(wchar)*, const(wchar)*, uint, size_t) {}

	// Runs `transfer` on `descriptor` in binary mode, failing rather than ending the process if `descriptor` is bad.
	private int guarded(int descriptor, scope int delegate() @nogc nothrow transfer) @trusted {
		assert(transfer !is null, "there is a transfer to run");

		auto previous = _set_thread_local_invalid_parameter_handler(&ignoreInvalidParameter);
		scope(exit) cast(void) _set_thread_local_invalid_parameter_handler(previous);
		if (_setmode(descriptor, binaryMode) < 0) return -1;
		return transfer();
	}
} else version(WASI) {
	// druntime declares no lseek for WASI.
	private extern(C) long lseek(int descriptor, long offset, int origin);
}


// --- tests -------------------------------------------------------------------

@system unittest {
	static import core.stdc.string;
	static import fp.testing;
	auto path = fp.testing.temporaryFile();
	assert(!path.isNull, "a temporary file name is made");
	scope(exit) fp.string.free(path);
	scope(exit) cast(void) core.stdc.stdio.remove(path.ptr);
	core.stdc.stdio.FILE* file = core.stdc.stdio.fopen(path.ptr, "w+b");
	assert(file !is null, "the temporary file opens");
	scope(exit) cast(void) core.stdc.stdio.fclose(file);
	immutable descriptor = Descriptor(core.stdc.stdio.fileno(file));

	static char[100_000] content;
	foreach (i, ref character; content)
		character = cast(char) (i % 7 == 0 ? '\n' : 'a' + i % 26);
	assert(writeAll(descriptor, content[]), "writing a large text succeeds");
	assert(writeAll(descriptor, ""), "writing nothing succeeds");
	assert(rewind(descriptor), "a file can be rewound");
	assert(!rewind(Descriptor.init), "a descriptor that is not open cannot be rewound");
	static char[content.length] readBack;
	size_t total = 0;
	char[4096] piece;
	while (true) {
		immutable got = readSome(descriptor, piece[]);
		if (got <= 0) break;
		core.stdc.string.memcpy(readBack.ptr + total, piece.ptr, got);
		total += got;
	}
	assert(total == content.length, "every byte written was read back");
	assert(readBack[] == content[], "the bytes read back are the bytes written");
	assert(readSome(descriptor, piece[]) == 0, "a read past the end finds the end");
	assert(readSome(descriptor, piece[0 .. 0]) == 0, "a read into nothing reads nothing");

	// A descriptor the runtime would translate is switched to binary first, and stays so.
	version(Windows) {
		enum int textMode = 0x4000;
		core.stdc.stdio.rewind(file);
		cast(void) _setmode(descriptor.raw, textMode);
		assert(writeSome(descriptor, "a\r\nb\n") == 5, "a text-mode descriptor is written in binary");
		core.stdc.stdio.rewind(file);
		cast(void) _setmode(descriptor.raw, textMode);
		assert(readSome(descriptor, piece[0 .. 5]) == 5, "a text-mode descriptor is read in binary");
		assert(piece[0 .. 5] == "a\r\nb\n", "no carriage return was added or dropped");
		assert(_setmode(descriptor.raw, binaryMode) == binaryMode, "the descriptor was left in binary mode");
	}

	// Open for writing only, it cannot be read; open for reading only, it cannot be written.
	core.stdc.stdio.FILE* writeOnly = core.stdc.stdio.fopen(path.ptr, "ab");
	assert(writeOnly !is null, "the file opens for appending");
	scope(exit) cast(void) core.stdc.stdio.fclose(writeOnly);
	assert(readSome(Descriptor(core.stdc.stdio.fileno(writeOnly)), piece[]) == -1, "a write-only descriptor cannot be read");
	core.stdc.stdio.FILE* readOnly = core.stdc.stdio.fopen(path.ptr, "rb");
	assert(readOnly !is null, "the file opens for reading");
	scope(exit) cast(void) core.stdc.stdio.fclose(readOnly);
	immutable readOnlyDescriptor = Descriptor(core.stdc.stdio.fileno(readOnly));
	assert(writeSome(readOnlyDescriptor, "x") == -1, "a read-only descriptor cannot be written");
	assert(!writeAll(readOnlyDescriptor, "x"), "a read-only descriptor cannot be written");
	assert(readSome(Descriptor.init, piece[]) == -1, "a descriptor that is not open cannot be read");
	assert(writeSome(Descriptor.init, "x") == -1, "a descriptor that is not open cannot be written");
	assert(!writeAll(Descriptor.init, "x"), "a descriptor that is not open cannot be written");

	// A pipe carries bytes from its writing end to its reading end, which ends once the writing end closes; a closed end is not open.
	version(WASI) {
		assert(createPipe().isNull, "WASI has no pipes");
	} else {
		auto pipe = createPipe().get;
		assert(writeAll(pipe.writing, "piped\n"), "writing to a pipe succeeds");
		assert(!rewind(pipe.reading), "a pipe cannot be rewound");
		assert(readSome(pipe.reading, piece[]) == 6, "the pipe carried every byte");
		assert(piece[0 .. 6] == "piped\n", "the pipe carried the bytes in order");
		assert(close(pipe.writing), "closing the writing end succeeds");
		assert(!close(pipe.writing), "a closed end cannot be closed again");
		assert(!writeAll(pipe.writing, "x"), "a closed end cannot be written");
		assert(readSome(pipe.reading, piece[]) == 0, "the reading end ends once the writing end closes");
		assert(close(pipe.reading), "closing the reading end succeeds");
	}
	assert(!close(Descriptor.init), "a descriptor that is not open cannot be closed");
}

@system unittest {
	static import fp.testing;
	auto path = fp.testing.temporaryFile();
	assert(!path.isNull, "a temporary file name is made");
	scope(exit) fp.string.free(path);
	const name = fp.string.slice(path);
	scope(exit) cast(void) core.stdc.stdio.remove(path.ptr);

	const writer = openFile(name, OpenMode.replace);
	assert(!writer.isNull, "the file opens for replacing");
	assert(writeAll(writer.get, "hello"), "writing succeeds");
	assert(close(writer.get), "closing succeeds");

	const appender = openFile(name, OpenMode.append);
	assert(!appender.isNull, "the file opens for appending");
	assert(writeAll(appender.get, " world"), "appending succeeds");
	assert(close(appender.get), "closing succeeds");

	const reader = openFile(name, OpenMode.read);
	assert(!reader.isNull, "the file opens for reading");
	char[16] buffer;
	assert(readSome(reader.get, buffer[]) == 11, "reading gets the whole file");
	assert(buffer[0 .. 11] == "hello world", "the append followed the write");
	assert(close(reader.get), "closing succeeds");

	const readWrite = openFile(name, OpenMode.readWrite);
	assert(!readWrite.isNull, "the file opens for reading and writing");
	assert(writeAll(readWrite.get, "HELLO"), "writing over the start succeeds");
	assert(rewind(readWrite.get), "rewinding succeeds");
	assert(readSome(readWrite.get, buffer[]) == 11, "readWrite keeps the file's length");
	assert(buffer[0 .. 11] == "HELLO world", "readWrite overwrote only the start");
	assert(close(readWrite.get), "closing succeeds");

	const updated = openFile(name, OpenMode.update);
	assert(!updated.isNull, "an existing file opens for updating");
	assert(writeAll(updated.get, "hello"), "writing over the start succeeds");
	assert(rewind(updated.get), "rewinding succeeds");
	assert(readSome(updated.get, buffer[]) == 11, "update keeps the file's length");
	assert(buffer[0 .. 11] == "hello world", "update overwrote only the start");
	assert(close(updated.get), "closing succeeds");
	assert(openFile("no/such/file", OpenMode.update).isNull, "update does not create a file");

	assert(openFile("no/such/directory/file", OpenMode.read).isNull, "a missing file cannot be read");

	// A path too long for the stack buffer is copied to the heap, and a refused copy fails the open.
	char[300] longPath = 'x';
	assert(openFile(longPath[], OpenMode.read).isNull, "a long path to no file opens nothing");
	const previous = fp.testing.limitAllocations(0);
	immutable refusedOpen = openFile(longPath[], OpenMode.read).isNull;
	fp.testing.restoreAllocator(previous);
	assert(refusedOpen, "a long path whose copy is refused opens nothing");
}

// A read or write that a signal interrupts `maxInterruptions` times running gives up with -1.
version(linux) @system unittest {
	static import core.atomic;
	static import core.sys.posix.fcntl;
	static import core.sys.posix.pthread;
	static import core.sys.posix.signal;

	// Signals the test thread until told to stop, so a blocked read or write keeps failing with EINTR.
	static struct Interrupter {
		core.sys.posix.pthread.pthread_t target;
		shared bool stop;
	}
	static extern(C) void* interruptRepeatedly(void* state) @nogc nothrow {
		auto interrupter = cast(Interrupter*) state;
		while (!core.atomic.atomicLoad(interrupter.stop)) {
			cast(void) core.sys.posix.signal.pthread_kill(interrupter.target, core.sys.posix.signal.SIGALRM);
			cast(void) core.sys.posix.unistd.usleep(20);
		}
		return null;
	}
	static extern(C) void ignoreSignal(int) @nogc nothrow {}

	// No SA_RESTART, so the signal fails a blocked call with EINTR instead of resuming it.
	core.sys.posix.signal.sigaction_t handler;
	handler.sa_handler = &ignoreSignal;
	cast(void) core.sys.posix.signal.sigemptyset(&handler.sa_mask);
	handler.sa_flags = 0;
	core.sys.posix.signal.sigaction_t previous;
	assert(core.sys.posix.signal.sigaction(core.sys.posix.signal.SIGALRM, &handler, &previous) == 0, "the handler installs");
	scope(exit) cast(void) core.sys.posix.signal.sigaction(core.sys.posix.signal.SIGALRM, &previous, null);

	int[2] ends;
	assert(core.sys.posix.unistd.pipe(ends) == 0, "the pipe opens");
	scope(exit) cast(void) core.sys.posix.unistd.close(ends[0]);
	scope(exit) cast(void) core.sys.posix.unistd.close(ends[1]);

	// Fills the pipe without blocking, so the next blocking write waits for room that never comes.
	immutable flags = core.sys.posix.fcntl.fcntl(ends[1], core.sys.posix.fcntl.F_GETFL);
	assert(core.sys.posix.fcntl.fcntl(ends[1], core.sys.posix.fcntl.F_SETFL, flags | core.sys.posix.fcntl.O_NONBLOCK) == 0, "the write end stops blocking");
	char[4096] filler = 'x';
	while (core.sys.posix.unistd.write(ends[1], filler.ptr, filler.length) > 0) {}
	assert(core.sys.posix.fcntl.fcntl(ends[1], core.sys.posix.fcntl.F_SETFL, flags) == 0, "the write end blocks again");

	// Runs `call` while another thread interrupts it, returning what it returned.
	static ptrdiff_t interrupted(scope ptrdiff_t delegate() @nogc nothrow call) @nogc nothrow {
		Interrupter interrupter;
		interrupter.target = core.sys.posix.pthread.pthread_self();
		core.sys.posix.pthread.pthread_t thread;
		assert(core.sys.posix.pthread.pthread_create(&thread, null, &interruptRepeatedly, &interrupter) == 0, "the interrupting thread starts");
		immutable result = call();
		core.atomic.atomicStore(interrupter.stop, true);
		assert(core.sys.posix.pthread.pthread_join(thread, null) == 0, "the interrupting thread joins");
		return result;
	}

	immutable wrote = interrupted(() => writeSome(Descriptor(ends[1]), filler[]));
	assert(wrote == -1, "a write interrupted every time gives up");
	assert(core.stdc.errno.errno == core.stdc.errno.EINTR, "the last failure was an interruption");

	// Empties the pipe without blocking, so the next blocking read waits for bytes that never come.
	assert(core.sys.posix.fcntl.fcntl(ends[0], core.sys.posix.fcntl.F_SETFL, core.sys.posix.fcntl.O_NONBLOCK) == 0, "the read end stops blocking");
	while (core.sys.posix.unistd.read(ends[0], filler.ptr, filler.length) > 0) {}
	assert(core.sys.posix.fcntl.fcntl(ends[0], core.sys.posix.fcntl.F_SETFL, 0) == 0, "the read end blocks again");

	immutable read = interrupted(() => readSome(Descriptor(ends[0]), filler[]));
	assert(read == -1, "a read interrupted every time gives up");
	assert(core.stdc.errno.errno == core.stdc.errno.EINTR, "the last failure was an interruption");
}
