/// Dynamic shared-library loading (`dlopen`/`dlsym` on POSIX, `LoadLibrary`/`GetProcAddress` on Windows): `Library`, `Extension`, `lastError`, `dynamicLoadingSupported`, `sharedLibraryExtension`, `loadShared`, `loadFirstFound`, `loadCurrentExecutable`, `lookup`, and `close`.
///
/// Because `-betterC` has no exceptions, every function here returns `null` or `false` on failure and records the reason in thread-local `lastError`, allowing `loadFirstFound` to try candidate paths in order.
///
/// Examples:
/// ---
/// static if (dynamicLoadingSupported) {
/// 	static immutable const(char)[][3] names = ["libc.so.6", "libSystem.B.dylib", "msvcrt"];
/// 	Library* cRuntime = loadFirstFound(names[]);
/// 	assert(cRuntime !is null);
/// 	scope(exit) cast(void) close(cRuntime);
/// 	assert(lookup("malloc", cRuntime) !is null);
/// }
/// ---
module fp.io.library;

static import fp.string;
version(Windows) static import fp.pointer;
version(Windows) static import fp.string.utf;

version(Posix) {
	static import core.sys.posix.dlfcn;
} else version(Windows) {
	static import core.sys.windows.winbase;
	static import core.sys.windows.windef;
}

@nogc nothrow:

/// Opaque handle to a loaded shared library.
struct Library;

/// Whether `loadShared` and `loadFirstFound` append `sharedLibraryExtension` to the names they are given.
enum Extension {
	/// Load each name exactly as given.
	asGiven,
	/// Append the platform's shared-library extension before loading.
	appendPlatform,
}

/// Reason the most recent loader call on the current thread failed, or null if none has failed.
/// Stored in thread-local storage so concurrent threads do not race on error diagnostics.
///
/// Examples:
/// ---
/// assert(loadShared("") is null);
/// assert(lastError !is null);
/// ---
const(char)* lastError = null;

/// True when the host platform supports dynamic shared-library loading (`dlopen` on non-WASI POSIX, `LoadLibrary` on Windows).
///
/// Examples:
/// ---
/// version(WASI) static assert(!dynamicLoadingSupported);
/// else version(Posix) static assert(dynamicLoadingSupported);
/// else version(Windows) static assert(dynamicLoadingSupported);
/// ---
enum bool dynamicLoadingSupported = () {
	version(WASI) return false;
	else version(Posix) return true;
	else version(Windows) return true;
	else return false;
}();

/// Platform filename extension for shared libraries, including the leading dot (`.so` on non-Darwin POSIX, `.dylib` on macOS, `.dll` on Windows).
///
/// Examples:
/// ---
/// version(OSX) static assert(sharedLibraryExtension == ".dylib");
/// else version(Windows) static assert(sharedLibraryExtension == ".dll");
/// else version(Posix) static assert(sharedLibraryExtension == ".so");
/// else static assert(sharedLibraryExtension == "");
/// ---
enum string sharedLibraryExtension = () {
	version(OSX) return ".dylib";
	else version(Windows) return ".dll";
	else version(Posix) return ".so";
	else return "";
}();

/// Loads a shared library by name or filesystem path.
///
/// Params:
///   path = Library name or path; most platforms also search their system library directories.
///   extension = Whether to append `sharedLibraryExtension` to `path` before loading.
///
/// Returns: A `Library*` handle to release with `close`, or null on failure (see `lastError`).
///
/// Examples:
/// ---
/// version(linux) {
/// 	Library* cRuntime = loadShared("libc.so.6");
/// 	assert(cRuntime !is null);
/// 	assert(close(cRuntime));
/// }
/// assert(loadShared("fp_definitely_not_a_library", Extension.appendPlatform) is null);
/// ---
Library* loadShared(scope const(char)[] path, Extension extension = Extension.asGiven) @trusted {
	static if (!dynamicLoadingSupported)
		return cast(Library*) fail("Dynamic loading is not supported on this platform.");
	else {
		// An empty path would become a null name, which `dlopen` treats as the current executable instead of failing.
		if (path.length == 0)
			return cast(Library*) fail("Library path is empty.");

		immutable suffix = extension == Extension.appendPlatform ? sharedLibraryExtension : "";
		fp.string.String name;
		scope(exit) fp.string.free(name);
		if (!fp.string.append(name, path, suffix))
			return cast(Library*) fail("Failed to allocate the library's path.");
		assert(fp.string.size(name) == path.length + suffix.length, "the library's path is the name and its suffix");

		version(Posix) {
			auto result = core.sys.posix.dlfcn.dlopen(fp.string.slice(name).ptr, core.sys.posix.dlfcn.RTLD_LAZY);
			if (result is null) return cast(Library*) fail(core.sys.posix.dlfcn.dlerror());
			return cast(Library*) result;
		} else version(Windows) {
			auto wide = fp.string.utf.toUtf16(fp.string.slice(name));
			if (wide.isNull) return cast(Library*) fail("Failed to convert the library's path to UTF-16.");
			scope(exit) fp.pointer.free(wide.get);
			auto result = core.sys.windows.winbase.LoadLibraryW(wide.get);
			if (result is null) return cast(Library*) fail("Failed to load library.");
			return cast(Library*) result;
		}
	}
}

/// Tries each candidate in `paths` in order and returns the first library that loads successfully.
///
/// Params:
///   paths = Candidate library names or paths to try sequentially.
///   extension = Whether to append `sharedLibraryExtension` to each candidate.
///
/// Returns: The first loaded `Library*` handle (release with `close`), or null if none loaded.
///
/// Examples:
/// ---
/// static if (dynamicLoadingSupported) {
/// 	static immutable const(char)[][3] names = ["libc.so.6", "libSystem.B.dylib", "msvcrt"];
/// 	Library* cRuntime = loadFirstFound(names[]);
/// 	assert(cRuntime !is null);
/// 	assert(close(cRuntime));
/// }
/// ---
Library* loadFirstFound(scope const(const(char)[])[] paths, Extension extension = Extension.asGiven) {
	assert(paths.ptr !is null || paths.length == 0, "non-empty paths slice has null pointer");

	foreach (path; paths)
		if (auto library = loadShared(path, extension))
			return library;
	return cast(Library*) fail("Failed to load any of the provided libraries!");
}

/// Opens the currently running host executable so `lookup` can resolve symbols exported by the host itself.
///
/// On POSIX, the host must be linked with `--export-dynamic` for its symbols to be visible.
/// On Windows, the executable is loaded by its own path and only explicitly exported symbols are visible.
///
/// Returns: A `Library*` handle to release with `close`, or null on failure (see `lastError`).
///
/// Examples:
/// ---
/// static if (dynamicLoadingSupported) {
/// 	Library* self = loadCurrentExecutable();
/// 	assert(self !is null);
/// 	assert(close(self));
/// }
/// ---
Library* loadCurrentExecutable() @trusted {
	static if (!dynamicLoadingSupported)
		return cast(Library*) fail("Dynamic loading is not supported on this platform.");
	else version(Posix) {
		auto result = core.sys.posix.dlfcn.dlopen(null, core.sys.posix.dlfcn.RTLD_LAZY);
		if (result is null) return cast(Library*) fail(core.sys.posix.dlfcn.dlerror());
		return cast(Library*) result;
	} else version(Windows) {
		wchar[executablePathCharacters] buffer;
		immutable size = core.sys.windows.winbase.GetModuleFileNameW(null, buffer.ptr, cast(uint) buffer.length);
		if (size == 0 || size >= buffer.length)
			return cast(Library*) fail("Failed to determine the current executable's path.");
		buffer[size] = '\0';

		auto result = core.sys.windows.winbase.LoadLibraryW(buffer.ptr);
		if (result is null) return cast(Library*) fail("Failed to load the current executable.");
		return cast(Library*) result;
	}
}

/// Resolves a symbol's address inside `library` (or inside the host executable when `library` is null).
///
/// Params:
///   name = Null-terminated (mangled) symbol name to look up.
///   library = Loaded library handle, or null to search the current executable.
///
/// Returns: Pointer to the symbol, or null if not found (see `lastError`).
///
/// Examples:
/// ---
/// static if (dynamicLoadingSupported) {
/// 	static immutable const(char)[][3] names = ["libc.so.6", "libSystem.B.dylib", "msvcrt"];
/// 	Library* cRuntime = loadFirstFound(names[]);
/// 	scope(exit) cast(void) close(cRuntime);
/// 	assert(lookup("malloc", cRuntime) !is null);
/// 	assert(lookup("fp_definitely_not_a_symbol", cRuntime) is null);
/// }
/// ---
void* lookup(scope const(char)* name, Library* library = null) @trusted {
	static if (!dynamicLoadingSupported)
		return fail("Dynamic loading is not supported on this platform.");
	else version(Posix) {
		// `RTLD_DEFAULT` searches the whole process: null on glibc, `(void*) -2` on macOS.
		version(OSX) enum searchEverything = cast(Library*) -2;
		else enum searchEverything = cast(Library*) null;

		assert(name !is null, "symbol name pointer must not be null");
		assert(*name != 0, "symbol name must not be empty");
		cast(void) core.sys.posix.dlfcn.dlerror(); // Clear any stale error before `dlsym`.
		auto result = core.sys.posix.dlfcn.dlsym(library is null ? searchEverything : library, name);
		if (auto error = core.sys.posix.dlfcn.dlerror()) return fail(error);
		return result;
	} else version(Windows) {
		auto handle = cast(core.sys.windows.windef.HMODULE) library;
		if (handle is null) {
			const self = loadCurrentExecutable();
			if (self is null) return null;
			handle = cast(core.sys.windows.windef.HMODULE) self;
		}
		auto result = core.sys.windows.winbase.GetProcAddress(handle, name);
		if (library is null) cast(void) core.sys.windows.winbase.FreeLibrary(handle);
		if (result is null) return fail("Failed to find function.");
		return cast(void*) result;
	}
}

/// Releases a library handle previously returned by `loadShared`, `loadFirstFound`, or `loadCurrentExecutable`.
///
/// Params:
///   library = Library handle to close.
///
/// Returns: True on success, or false on failure (see `lastError`).
///
/// Examples:
/// ---
/// static if (dynamicLoadingSupported) {
/// 	Library* self = loadCurrentExecutable();
/// 	assert(close(self));
/// }
/// ---
bool close(Library* library) @trusted {
	static if (!dynamicLoadingSupported)
		return cast(bool) fail("Dynamic loading is not supported on this platform.");
	else version(Posix) {
		assert(library !is null, "cannot close a null library handle");
		cast(void) core.sys.posix.dlfcn.dlerror();
		cast(void) core.sys.posix.dlfcn.dlclose(library);
		if (auto error = core.sys.posix.dlfcn.dlerror()) {
			lastError = error;
			return false;
		}
		return true;
	} else version(Windows) {
		if (!core.sys.windows.winbase.FreeLibrary(cast(core.sys.windows.windef.HMODULE) library)) {
			lastError = "Failed to close library.";
			return false;
		}
		return true;
	}
}

// --- helpers ---

// Records `reason` in `lastError` and returns null, so a loader function reports a failure in one statement.
private void* fail(const(char)* reason) {
	assert(reason !is null, "failure reason pointer must not be null");
	assert(*reason != 0, "failure reason string must not be empty");

	lastError = reason;
	return null;
}

// How many UTF-16 code units `loadCurrentExecutable` allows for the executable's path on Windows.
private enum size_t executablePathCharacters = 1024;

version(unittest) {
	/// Exported symbol used by `loadCurrentExecutable` tests to verify self-lookup across POSIX (`--export-dynamic`) and Windows.
	///
	/// Examples:
	/// ---
	/// fpLibraryTestSymbol();
	/// ---
	export extern(C) void fpLibraryTestSymbol() {}

	// Standard C runtime library names searched across Linux, macOS, and Windows.
	version(Windows)
		private immutable const(char)[][2] cRuntimeNames = ["msvcrt", "ucrtbase"];
	else
		private immutable const(char)[][3] cRuntimeNames =
			["libc.so.6", "libSystem.B.dylib", "libc"];
}

static if (dynamicLoadingSupported)
@system unittest {
	auto plain = loadFirstFound(cRuntimeNames[], Extension.asGiven);
	auto decorated = loadFirstFound(cRuntimeNames[], Extension.appendPlatform);
	scope(exit) if (plain !is null) assert(close(plain), "closing plain libc handle should succeed");
	scope(exit) if (decorated !is null) assert(close(decorated), "closing decorated libc handle should succeed");

	auto library = plain !is null ? plain : decorated;
	assert(library !is null, "loading system C runtime should succeed");

	assert(lookup("malloc", library) !is null, "malloc should resolve in C runtime");
	assert(lookup("fp_definitely_not_a_symbol", library) is null, "unknown symbol should return null");
	assert(lastError !is null, "failed symbol lookup should populate lastError");
}

@system unittest {
	assert(loadShared("fp_definitely_not_a_library", Extension.asGiven) is null, "missing library should fail to load");
	assert(lastError !is null, "failed loadShared should populate lastError");
	assert(loadShared("fp_definitely_not_a_library", Extension.appendPlatform) is null, "missing decorated library should fail to load");

	assert(loadShared("", Extension.asGiven) is null, "empty library path should fail to load");
	assert(lastError !is null, "empty path failure should populate lastError");

	static immutable const(char)[][2] nothing = [
		"fp_no_such_library_a", "fp_no_such_library_b",
	];
	assert(loadFirstFound(nothing[], Extension.asGiven) is null, "loadFirstFound should fail when no candidate exists");
	assert(lastError !is null, "failed loadFirstFound should populate lastError");
}

@system unittest {
	static import fp.testing;
	auto previous = fp.testing.limitAllocations(0);
	const library = loadShared("libc.so.6", Extension.asGiven);
	fp.testing.restoreAllocator(previous);

	assert(library is null, "allocation refusal should fail loadShared");
	assert(lastError !is null, "allocation refusal should set lastError");

	previous = fp.testing.limitAllocations(0);
	const decorated = loadShared("fp_definitely_not_a_library", Extension.appendPlatform);
	fp.testing.restoreAllocator(previous);
	assert(decorated is null, "allocation refusal for a decorated name should fail loadShared");
	assert(lastError !is null, "allocation refusal for a decorated name should set lastError");
}

version(linux)
@system unittest {
	// The process depends on libc, so it stays mapped after its handle closes, and closing that handle again fails safely with `dlerror` as `lastError`.
	auto cRuntime = loadShared("libc.so.6");
	assert(cRuntime !is null, "libc.so.6 should load");
	assert(close(cRuntime), "the first close of libc's handle should succeed");
	lastError = null;
	assert(!close(cRuntime), "a second close of the same handle should fail");
	assert(lastError !is null, "a failed close should populate lastError");
}

version(Windows)
@system unittest {
	assert(!close(null), "FreeLibrary should reject a null handle");
	assert(lastError !is null, "failed close should populate lastError");
}

static if (dynamicLoadingSupported)
@system unittest {
	auto self = loadCurrentExecutable();
	assert(self !is null, "loadCurrentExecutable should succeed");
	scope(exit) assert(close(self), "closing executable handle should succeed");
	assert(lookup("fpLibraryTestSymbol", self) !is null, "exported host symbol should resolve via self handle");
	assert(lookup("fpLibraryTestSymbol", null) !is null, "exported host symbol should resolve via null handle");
}
