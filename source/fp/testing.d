/// Helpers for tests of code built on libfp: an allocator that refuses on demand, so every path that handles a refused allocation can be reached.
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

static import fp.pointer;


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
	assert(fp.pointer.allocator is previous, "invariant holds");
	fp.dynarray.free(b);
}
