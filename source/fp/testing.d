/// Test utilities for `-betterC` code built on libfp: a test runner (`runTests`), allocation-failure injection (`limitAllocations`, `acquisitionRefused`), scratch files, descriptor redirection, abort catching, and debugger breakpoints (`breakpoint`, `debuggerAttached`, `breakpointIfDebugging`, `countBreakpoints`).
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

/// A descriptor `redirect` pointed elsewhere, and a duplicate of where it pointed before, which `restore` puts back.
struct Redirected {
	fp.io.Descriptor descriptor; /// The descriptor redirected.
	/// Saved duplicate of the redirected file descriptor.
	fp.io.Descriptor saved;
}

/// Points the open descriptor `descriptor`, such as `fp.io.Console.error`, where the open descriptor `target` points, such as a `ScratchFile`'s, so a test can quiet or read back what a call writes there; `restore` puts it back.
///
/// Returns an empty `Nullable` if `descriptor` could not be duplicated or redirected, leaving it as it was, and always on WASI, which cannot renumber descriptors this way.
///
/// Params:
///   descriptor = File descriptor.
///   target = Open descriptor that `descriptor` should temporarily point to.
///
/// Returns: `Redirected` guard for `restore`, or an empty `Nullable` on failure or WASI.
///
/// Examples:
/// ---
/// static import fp.io;
/// static import fp.string;
/// auto scratch = openScratchFile();
/// scope(exit) free(scratch.get);
/// version(WASI) {} else {
/// 	auto redirected = redirect(fp.io.Console.error, scratch.get.descriptor).get;
/// 	assert(!fp.io.print(fp.io.Console.error, "quiet").isNull);
/// 	restore(redirected);
/// 	auto written = fp.io.readFile(fp.string.slice(scratch.get.path)).get;
/// 	scope(exit) fp.string.free(written);
/// 	assert(fp.string.equal(written, "quiet"));
/// }
/// ---
std.typecons.Nullable!Redirected redirect(fp.io.Descriptor descriptor, fp.io.Descriptor target) @trusted {
	version(WASI) {
		return typeof(return).init;
	} else {
		version(Windows) {
			immutable saved = _dup(descriptor.raw);
			immutable moved = saved >= 0 && _dup2(target.raw, descriptor.raw) == 0;
		} else {
			static import core.sys.posix.unistd;
			immutable saved = core.sys.posix.unistd.dup(descriptor.raw);
			immutable moved = saved >= 0 && core.sys.posix.unistd.dup2(target.raw, descriptor.raw) == descriptor.raw;
		}
		assert(!moved || saved != descriptor.raw, "the saved duplicate is a different descriptor");
		if (moved) return typeof(return)(Redirected(descriptor, fp.io.Descriptor(saved)));
		if (saved >= 0) cast(void) fp.io.close(fp.io.Descriptor(saved));
		return typeof(return).init;
	}
}

/// Points `redirected.descriptor` back where it pointed before `redirect`, closes the duplicate, and leaves `redirected` empty.
/// A `dup2` or `close` that fails is ignored, which can leave the descriptor redirected; it reports nothing.
///
/// Params:
///   redirected = Redirection guard to undo and clear.
///
/// Examples:
/// ---
/// static import fp.io;
/// auto scratch = openScratchFile();
/// scope(exit) free(scratch.get);
/// auto redirected = redirect(fp.io.Console.output, scratch.get.descriptor);
/// if (!redirected.isNull) restore(redirected.get);
/// ---
void restore(ref Redirected redirected) @trusted {
	assert(redirected.descriptor.raw >= 0, "the redirected descriptor is open");
	assert(redirected.saved.raw >= 0, "the saved duplicate is open");

	version(WASI) {} else {
		version(Windows) {
			cast(void) _dup2(redirected.saved.raw, redirected.descriptor.raw);
		} else {
			static import core.sys.posix.unistd;
			cast(void) core.sys.posix.unistd.dup2(redirected.saved.raw, redirected.descriptor.raw);
		}
		cast(void) fp.io.close(redirected.saved);
	}
	redirected = Redirected.init;
}


// --- catching abort ----------------------------------------------------------

/// Whether `aborts` exists: on WASI `abort` traps, ending every thread, so nothing can catch it.
///
/// Examples:
/// ---
/// static if (catchesAborts) assert(!aborts(() {}));
/// ---
version(WASI) {
	enum bool catchesAborts = false;
} else {
	/// Ditto
	enum bool catchesAborts = true;
}

version(WASI) {} else {
	/// Runs `attempt` and reports whether it called C's `abort`, as `fp.io.abort` does, by catching its `SIGABRT` and jumping back out of the handler.
	/// An abort abandons `attempt` where it stood: its `scope(exit)` blocks do not run and what it allocated leaks, so keep it small.
	/// It installs a process-wide `SIGABRT` handler and jumps through one process-wide buffer, so no two threads may use it at once.
	/// It cannot fail; it asserts if the handler cannot be installed.
	/// It exists only where `catchesAborts` is true.
	///
	/// Params:
	///   attempt = Code that may call `abort`.
	///
	/// Returns: True if `attempt` aborted, false if it returned.
	///
	/// Examples:
	/// ---
	/// static import fp.io;
	/// static if (catchesAborts) {
	/// 	assert(aborts(() { fp.io.abort("fp.testing: an expected abort\n"); }));
	/// 	assert(!aborts(() {}));
	/// }
	/// ---
	bool aborts(scope void delegate() @nogc nothrow attempt) @trusted {
		version(Posix) {
			core.sys.posix.signal.sigaction_t action, saved;
			immutable emptied = core.sys.posix.signal.sigemptyset(&action.sa_mask) == 0;
			assert(emptied, "an empty signal mask can always be made");
			action.sa_handler = &onAbort;
			immutable installed = core.sys.posix.signal.sigaction(core.sys.posix.signal.SIGABRT, &action, &saved) == 0;
		} else version(Windows) {
			AbortHandler saved = signal(windowsSigabrt, &onAbort);
			immutable installed = saved !is signalError;
		}
		assert(installed, "the SIGABRT handler installs");

		// `setjmp` records the frame it was called from, so it must be called here, in the frame being returned to.
		version(FpUnderscoredSigsetjmp) {
			immutable landed = __sigsetjmp(abortEscape.ptr, 1) != 0;
		} else version(Posix) {
			immutable landed = sigsetjmp(abortEscape.ptr, 1) != 0;
		} else version(Windows) {
			immutable landed = _setjmp(abortEscape.ptr, null) != 0;
		}

		// `__gshared` because a local's value across a `longjmp` is whatever the optimiser left in its register.
		__gshared bool aborted;
		aborted = true;
		if (!landed) {
			attempt();
			aborted = false;
		}

		version(Posix) {
			immutable restored = core.sys.posix.signal.sigaction(core.sys.posix.signal.SIGABRT, &saved, null) == 0;
			assert(restored, "the previous SIGABRT handler goes back");
		} else version(Windows) {
			cast(void) signal(windowsSigabrt, saved);
		}
		return aborted;
	}
}


// --- breakpoints -------------------------------------------------------------

/// Whether `breakpoint` traps and `countBreakpoints` exists: on WASI WebAssembly has no resumable trap instruction, so `breakpoint` is a no-op and nothing is caught.
///
/// Examples:
/// ---
/// static if (catchesBreakpoints) assert(countBreakpoints(() { breakpoint(); }) == 1);
/// ---
version(WASI) {
	enum bool catchesBreakpoints = false;
} else {
	/// Ditto
	enum bool catchesBreakpoints = true;
}

/// Triggers a debugger breakpoint: `int 3` on x86/x86-64, `brk` on Linux and Windows AArch64, `raise(SIGTRAP)` on other POSIX targets, and a no-op on WASI.
/// Without an attached debugger or a handler such as `countBreakpoints`, trapping terminates the process with `SIGTRAP` on POSIX or `EXCEPTION_BREAKPOINT` on Windows.
///
/// Examples:
/// ---
/// static if (catchesBreakpoints) {
/// 	assert(countBreakpoints(() { breakpoint(); }) == 1);
/// } else {
/// 	breakpoint();
/// }
/// ---
pragma(inline, true)
void breakpoint() @trusted {
	version(WASI) {
		// WebAssembly has no resumable debug trap; `llvm_debugtrap` lowers to `unreachable`.
	} else version(Windows) {
		version(LDC) {
			static import ldc.intrinsics;
			ldc.intrinsics.llvm_debugtrap();
		} else {
			static import core.sys.windows.winbase;
			core.sys.windows.winbase.DebugBreak();
		}
	} else version(Posix) {
		version(LDC) {
			version(X86_64) {
				static import ldc.intrinsics;
				ldc.intrinsics.llvm_debugtrap();
			} else version(X86) {
				static import ldc.intrinsics;
				ldc.intrinsics.llvm_debugtrap();
			} else version(linux) {
				version(AArch64) {
					static import ldc.intrinsics;
					ldc.intrinsics.llvm_debugtrap();
				} else {
					cast(void) raiseSignal(core.sys.posix.signal.SIGTRAP);
				}
			} else {
				cast(void) raiseSignal(core.sys.posix.signal.SIGTRAP);
			}
		} else {
			cast(void) raiseSignal(core.sys.posix.signal.SIGTRAP);
		}
	}
}

/// Reports whether a debugger is currently attached to this process: `IsDebuggerPresent` on Windows, `TracerPid` in `/proc/self/status` on Linux, `P_TRACED` from `sysctl` on macOS, and `false` on WASI or other platforms.
/// Performs no heap allocation.
///
/// Returns: `true` if a debugger is detected, `false` otherwise.
///
/// Examples:
/// ---
/// cast(void) debuggerAttached();
/// ---
bool debuggerAttached() @trusted {
	version(Windows) {
		static import core.sys.windows.winbase;
		return core.sys.windows.winbase.IsDebuggerPresent() != 0;
	} else version(linux) {
		auto status = fp.io.openFile("/proc/self/status");
		if (status.isNull) return false;
		scope(exit) cast(void) fp.io.close(status.get);
		char[4096] buffer;
		immutable size = fp.io.readSome(status.get, buffer[]);
		if (size <= 0) return false;
		return tracerPidNonZero(buffer[0 .. size]);
	} else version(OSX) {
		static import core.stdc.string;
		static import core.sys.darwin.sys.sysctl;
		static import core.sys.posix.unistd;
		ubyte[648] info;
		size_t infoSize = info.sizeof;
		int[4] mib = [
			core.sys.darwin.sys.sysctl.CTL_KERN,
			core.sys.darwin.sys.sysctl.KERN_PROC,
			core.sys.darwin.sys.sysctl.KERN_PROC_PID,
			core.sys.posix.unistd.getpid(),
		];
		if (core.sys.darwin.sys.sysctl.sysctl(mib.ptr, 4, info.ptr, &infoSize, null, 0) != 0 || infoSize < 36) return false;
		int flags;
		core.stdc.string.memcpy(&flags, info.ptr + 32, flags.sizeof);
		return (flags & 0x00000800) != 0;
	} else {
		return false;
	}
}

/// Triggers `breakpoint` only when `debuggerAttached` is true, and does nothing otherwise, so diagnostic breakpoints left in code do not terminate unattached runs.
///
/// Examples:
/// ---
/// static if (catchesBreakpoints) {
/// 	immutable hits = countBreakpoints(() { breakpointIfDebugging(); });
/// 	assert(hits == (debuggerAttached() ? 1 : 0));
/// } else {
/// 	breakpointIfDebugging();
/// }
/// ---
pragma(inline, true)
void breakpointIfDebugging() @trusted {
	if (debuggerAttached()) breakpoint();
}

version(WASI) {} else {
	/// Runs `attempt`, catching every breakpoint it hits and resuming execution after each one, and returns how many breakpoints fired.
	/// It installs a process-wide `SIGTRAP` handler on POSIX or a vectored exception handler on Windows, so no two threads may use it at once and calls may not nest.
	/// It cannot fail; it asserts if the handler cannot be installed or removed.
	/// It exists only where `catchesBreakpoints` is true.
	///
	/// Params:
	///   attempt = Code that may trigger `breakpoint`.
	///
	/// Returns: Number of breakpoints hit while `attempt` ran.
	///
	/// Examples:
	/// ---
	/// static if (catchesBreakpoints) {
	/// 	assert(countBreakpoints(() {}) == 0);
	/// 	assert(countBreakpoints(() { breakpoint(); breakpoint(); }) == 2);
	/// }
	/// ---
	size_t countBreakpoints(scope void delegate() @nogc nothrow attempt) @trusted {
		assert(!catchingBreakpoints, "already catching breakpoints");

		version(Posix) {
			core.sys.posix.signal.sigaction_t action, saved;
			immutable emptied = core.sys.posix.signal.sigemptyset(&action.sa_mask) == 0;
			assert(emptied, "an empty signal mask can always be made");
			action.sa_sigaction = &onBreakpoint;
			action.sa_flags = core.sys.posix.signal.SA_SIGINFO;
			immutable installed = core.sys.posix.signal.sigaction(core.sys.posix.signal.SIGTRAP, &action, &saved) == 0;
			assert(installed, "the SIGTRAP handler installs");
		} else version(Windows) {
			static import core.sys.windows.winbase;
			void* handle;
			handle = core.sys.windows.winbase.AddVectoredExceptionHandler(1, &onBreakpoint);
			assert(handle !is null, "the breakpoint handler installs");
		}

		breakpointHits = 0;
		catchingBreakpoints = true;
		attempt();
		catchingBreakpoints = false;
		immutable hits = breakpointHits;

		version(Posix) {
			immutable restored = core.sys.posix.signal.sigaction(core.sys.posix.signal.SIGTRAP, &saved, null) == 0;
			assert(restored, "the previous SIGTRAP handler goes back");
		} else version(Windows) {
			immutable removed = core.sys.windows.winbase.RemoveVectoredExceptionHandler(handle) != 0;
			assert(removed, "the breakpoint handler is removed");
		}
		return hits;
	}
}


// --- helpers -----------------------------------------------------------------

// How many unique names `temporaryFile` tries on WASI, which has no mkstemp, before giving up.
private enum size_t maxNameAttempts = 1000;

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

version(Windows) {
	private extern(C) {
		int _dup(int descriptor);
		int _dup2(int from, int to);
		int _close(int descriptor);
	}
}

// druntime passes `sigjmp_buf` by value and lacks it on Darwin, so these take an oversized buffer by pointer.
version(WASI) {} else version(Posix) {
	static import core.sys.posix.signal;

	// glibc and uClibc export only `__sigsetjmp`, their `sigsetjmp` being a macro around it.
	version(CRuntime_Glibc) {
		version = FpUnderscoredSigsetjmp;
	} else version(CRuntime_UClibc) {
		version = FpUnderscoredSigsetjmp;
	}

	version(FpUnderscoredSigsetjmp) {
		private extern(C) int __sigsetjmp(void* buffer, int saveMask);
	} else {
		private extern(C) int sigsetjmp(void* buffer, int saveMask);
	}
	private extern(C) void siglongjmp(void* buffer, int value);

	// Larger than any C library's `sigjmp_buf`: glibc's on PowerPC, the biggest, is just under 600 bytes.
	private enum size_t jumpBufferBytes = 1024;
	private __gshared align(16) ubyte[jumpBufferBytes] abortEscape;
} else version(Windows) {
	// The MS C runtime calls a `SIGABRT` handler from inside `abort`, so a plain `longjmp` leaves it; a null frame skips SEH unwinding.
	private extern(C) int _setjmp(void* buffer, void* frame);
	private extern(C) void longjmp(void* buffer, int value);

	// `core.stdc.signal` declares `signal` without `@nogc nothrow`, so bind it here.
	private alias AbortHandler = extern(C) void function(int) @nogc nothrow;
	private extern(C) AbortHandler signal(int signalNumber, AbortHandler handler);
	private enum int windowsSigabrt = 22;
	// What `signal` returns when it cannot install a handler.
	private enum AbortHandler signalError = cast(AbortHandler) cast(void*) -1;

	// x86-64's `jmp_buf`, the largest, is 256 bytes.
	private enum size_t jumpBufferBytes = 512;
	private __gshared align(16) ubyte[jumpBufferBytes] abortEscape;
}

version(WASI) {} else {
	private extern(C) void onAbort(int) {
		// Windows resets a handler to the default as it raises, so reinstall it to keep one arming good for any number of aborts.
		version(Windows) {
			cast(void) signal(windowsSigabrt, &onAbort);
			longjmp(abortEscape.ptr, 1);
		} else version(Posix) {
			siglongjmp(abortEscape.ptr, 1);
		}
	}

	private __gshared bool catchingBreakpoints;
	private __gshared size_t breakpointHits;

	version(Posix) {
		// `core.stdc.signal.raise` lacks `@nogc nothrow` on some targets, so bind it directly.
		private extern(C) pragma(mangle, "raise") int raiseSignal(int signalNumber);

		private extern(C) void onBreakpoint(int, core.sys.posix.signal.siginfo_t* info, void* context) {
			++breakpointHits;
			// On Linux AArch64, `brk` leaves the program counter at the trap instruction; advance past it to resume.
			version(linux) version(AArch64) {
				if (info !is null && info.si_code == core.sys.posix.signal.TRAP_BRKPT && context !is null) {
					static import core.sys.posix.ucontext;
					(cast(core.sys.posix.ucontext.ucontext_t*) context).uc_mcontext.pc += 4;
				}
			}
		}
	} else version(Windows) {
		private extern(Windows) int onBreakpoint(core.sys.windows.winnt.PEXCEPTION_POINTERS info) {
			static import core.sys.windows.winbase;
			static import core.sys.windows.winnt;
			if (info is null || info.ExceptionRecord is null || info.ExceptionRecord.ExceptionCode != core.sys.windows.winbase.EXCEPTION_BREAKPOINT)
				return core.sys.windows.winbase.EXCEPTION_CONTINUE_SEARCH;
			++breakpointHits;
			version(X86_64) {
				info.ContextRecord.Rip += 1;
			} else version(X86) {
				info.ContextRecord.Eip += 1;
			} else version(AArch64) {
				info.ContextRecord.Pc += 4;
			}
			return core.sys.windows.winbase.EXCEPTION_CONTINUE_EXECUTION;
		}
	}
}

version(linux) {
	private bool tracerPidNonZero(const(char)[] status) @safe {
		enum prefix = "TracerPid:";
		size_t position = 0;
		while (position + prefix.length <= status.length) {
			immutable atLineStart = position == 0 || status[position - 1] == '\n';
			if (atLineStart && status[position .. position + prefix.length] == prefix) {
				size_t cursor = position + prefix.length;
				while (cursor < status.length && (status[cursor] == ' ' || status[cursor] == '\t'))
					++cursor;
				while (cursor < status.length && status[cursor] >= '0' && status[cursor] <= '9') {
					if (status[cursor] != '0') return true;
					++cursor;
				}
				return false;
			}
			++position;
		}
		return false;
	}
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

@system unittest {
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
	assert(fp.io.writeAll(scratch.get.descriptor, "printed"), "writing to the scratch file succeeds");
	// A descriptor redirected into the scratch file writes there until it is restored, and one that is not open cannot be redirected.
	version(WASI) {
		assert(redirect(fp.io.Console.error, scratch.get.descriptor).isNull, "WASI cannot redirect descriptors");
	} else {
		auto pipe = fp.io.createPipe().get;
		auto redirected = redirect(pipe.writing, scratch.get.descriptor).get;
		assert(redirected.descriptor == pipe.writing, "the guard names the redirected descriptor");
		assert(fp.io.writeAll(pipe.writing, " twice"), "writing through the redirected descriptor succeeds");
		restore(redirected);
		assert(redirected.descriptor == fp.io.Descriptor.init, "restoring empties the guard");
		assert(fp.io.writeAll(pipe.writing, "piped"), "writing to the restored descriptor succeeds");
		char[5] piped;
		assert(fp.io.readSome(pipe.reading, piped[]) == 5, "the restored descriptor writes to the pipe again");
		assert(piped == "piped", "only what was written after restoring reached the pipe");
		assert(fp.io.close(pipe.reading), "closing the reading end succeeds");
		assert(fp.io.close(pipe.writing), "closing the writing end succeeds");
		assert(redirect(fp.io.Descriptor.init, scratch.get.descriptor).isNull, "a descriptor that is not open cannot be redirected");
		assert(redirect(fp.io.Console.error, fp.io.Descriptor.init).isNull, "a descriptor cannot be pointed at one that is not open");
	}
	auto printed = fp.io.readFile(fp.string.slice(scratchPath));
	version(WASI) {
		immutable expected = "printed";
	} else {
		immutable expected = "printed twice";
	}
	assert(!printed.isNull, "the scratch file reads back");
	assert(fp.string.equal(printed.get, expected), "the scratch file holds what was written and redirected to it");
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

// Aborts are caught one after another, each putting the handler back, and an attempt that returns did not abort.
version(WASI) {} else {
	@system unittest {
		assert(aborts(() { fp.io.abort("fp.testing: an expected abort\n"); }), "an abort is caught");
		assert(aborts(() { fp.io.abort("fp.testing: another expected abort\n"); }), "a second abort is caught, so the handler went back");
		assert(!aborts(() {}), "an attempt that returns did not abort");
	}
}

// Breakpoints are counted and resumed across calls, and debugger detection parses status without allocating.
@system unittest {
	static if (catchesBreakpoints) {
		assert(countBreakpoints(() {}) == 0, "an attempt without breakpoints reports zero hits");
		int reached = 0;
		immutable single = countBreakpoints(() {
			breakpoint();
			reached = 1;
		});
		assert(single == 1, "one breakpoint is caught");
		assert(reached == 1, "execution resumes after the breakpoint");

		immutable multiple = countBreakpoints(() {
			breakpoint();
			breakpoint();
			breakpoint();
		});
		assert(multiple == 3, "every breakpoint in the attempt is counted");

		immutable conditional = countBreakpoints(() { breakpointIfDebugging(); });
		assert(conditional == (debuggerAttached() ? 1 : 0), "breakpointIfDebugging traps only when a debugger is attached");
	} else {
		breakpoint();
		breakpointIfDebugging();
		assert(!debuggerAttached(), "WASI has no attached debugger");
	}

	const previous = limitAllocations(0);
	cast(void) debuggerAttached();
	restoreAllocator(previous);

	version(linux) {
		assert(!tracerPidNonZero("Name:\ttest\nTracerPid:\t0\nUid:\t1000\n"), "zero TracerPid means no debugger");
		assert(tracerPidNonZero("Name:\ttest\nTracerPid:\t42\nUid:\t1000\n"), "non-zero TracerPid means a debugger is attached");
		assert(tracerPidNonZero("TracerPid:   007\n"), "leading spaces and zeros before a non-zero digit still count");
		assert(!tracerPidNonZero("FakeTracerPid:\t99\nTracerPid:\t0\n"), "only a TracerPid at line start is matched");
		assert(!tracerPidNonZero("Name:\ttest\nUid:\t1000\n"), "missing TracerPid reports false");
	}
}
