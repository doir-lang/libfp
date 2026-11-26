/// Growable paged array whose elements never move in memory, because growth appends new fixed-size pages instead of reallocating existing ones.
/// Use this whenever pointers or references to existing elements must stay valid across further insertions.
///
/// `PagedArray` is type-erased (storing `elementSize` at runtime) for generic storage engines; use `create!T` to get the typed wrapper `PagedArrayOf!T`.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int();
/// scope(exit) array.free();
/// assert(array.pushBack(1));
/// int* first = &array[0];
/// foreach (i; 0 .. 5000)
/// 	assert(array.pushBack(i));
/// assert(&array[0] is first);
/// ---
module fp.pagedarray;

static import core.stdc.string;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
version(unittest) static import fp.testing;


/// The page size `create` uses unless told otherwise.
///
/// Examples:
/// ---
/// assert(pageElements(create(1)) == defaultPageBytes);
/// ---
enum size_t defaultPageBytes = 4096;

/// Plain data with no methods: every operation is a free function, taking the array by `ref` when it changes it and by value when it only reads it.
/// `free` releases everything it owns, and `shrinkToFit` releases the pages past the elements.
/// Copying one copies a handle to the same pages, not the elements.
///
/// Element lifetimes are ended by the `finalizer` the array stores, which `create!T` sets from the element type; an array made with `create(elementSize)` has none, so its elements are treated as bytes.
///
/// Examples:
/// ---
/// PagedArray array = create(8);
/// scope(exit) free(array);
/// assert(array.elementSize == 8);
/// assert(empty(array));
/// ---
struct PagedArray {
	size_t elementSize = 0; /// Bytes per element.
	fp.lifecycle.Finalizer finalizer = null; /// Ends an element's lifetime when it is popped, cleared or freed; null when its lifetime is its bytes.
	size_t pageShift = 0; /// Log2 of elements per page.
	size_t count = 0; /// Number of live elements.
	fp.dynarray.DynamicArray!(ubyte*) pages; /// Allocated page pointers.
}

/// A `PagedArray` of `T`s, as `create!T` returns it: `array[i]` is element `i` by `ref`, and every function taking a `PagedArray` accepts it.
///
/// Params:
///   T = Element type stored in the paged array.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int();
/// scope(exit) free(array);
/// assert(pushBack(array, 7));
/// array[0] = 8;
/// assert(array[0] == 8);
/// assert(size(array) == 1);
/// ---
struct PagedArrayOf(T) {
	PagedArray base; /// The type-erased array this views.
	alias base this;

	/// Element `i`, which stays where it is until popped or the array is freed or shrunk past it.
	///
	/// Params:
	///   i = Element index (`< size`).
	///
	/// Returns: Mutable reference to element `i`.
	///
	/// Examples:
	/// ---
	/// PagedArrayOf!int array = create!int();
	/// scope(exit) free(array);
	/// assert(pushBack(array, 7));
	/// int* element = &array[0];
	/// assert(*element == 7);
	/// ---
	ref T opIndex(size_t i) @trusted {
		assert(T.sizeof == base.elementSize, "element type size matches paged array elementSize");
		assert(i < base.count, "index is within paged array bounds");

		return *cast(T*) get(base, i);
	}

	/// Ditto
	///
	/// Params:
	///   i = Element index (`< size`).
	///
	/// Returns: Read-only reference to element `i`.
	ref const(T) opIndex(size_t i) const @trusted {
		assert(T.sizeof == base.elementSize, "element type size matches paged array elementSize");
		assert(i < base.count, "index is within paged array bounds");

		return *cast(const(T)*) get(base, i);
	}
}


@nogc nothrow:


// --- creation and freeing ----------------------------------------------------

/// An empty array of `elementSize`-byte elements, `elementSize` greater than zero, or a `PagedArrayOf!T`.
/// Pages hold a power-of-two number of elements, the fewest that fill at least `pageBytes`, so an index splits into page and offset by shift and mask.
/// Nothing is allocated until the first element is added.
///
/// Params:
///   elementSize = Nonzero byte size of each element.
///   pageBytes = Minimum target byte size per page.
///
/// Returns: Empty `PagedArray` configured for `elementSize`-byte elements.
///
/// Examples:
/// ---
/// PagedArray bytes = create(1, 100);
/// assert(pageElements(bytes) == 128);
/// free(bytes);
///
/// PagedArrayOf!int ints = create!int();
/// assert(ints.elementSize == int.sizeof);
/// free(ints);
/// ---
PagedArray create(size_t elementSize, size_t pageBytes = defaultPageBytes) {
	assert(elementSize > 0, "elements take up bytes");
	assert(pageBytes > 0, "a page takes up bytes");

	PagedArray array;
	array.elementSize = elementSize;
	while ((size_t(1) << array.pageShift) * elementSize < pageBytes) {
		assert((size_t(1) << array.pageShift) <= size_t.max / elementSize / 2, "doubling the page cannot overflow its byte count");
		++array.pageShift;
	}

	assert(pageElements(array) * elementSize >= pageBytes, "a page fills at least pageBytes");
	assert(validateInvariants(array), "create leaves the array valid");
	return array;
}

/// Ditto
///
/// Params:
///   T = Element type.
///   pageBytes = Minimum target byte size per page.
///
/// Returns: Empty `PagedArrayOf!T` with `T`'s size and finalizer.
PagedArrayOf!T create(T)(size_t pageBytes = defaultPageBytes) {
	mixin fp.pointer.requireAlignable!T;

	PagedArray array = create(T.sizeof, pageBytes);
	array.finalizer = fp.lifecycle.finalizerOf!T();

	assert(array.elementSize == T.sizeof, "a typed array's elements are Ts");
	assert(array.count == 0, "a new array is empty");
	assert(validateInvariants(array), "create leaves the array valid");
	return PagedArrayOf!T(array);
}

/// Releases every page and empties the array, ending the elements' lifetimes first if the array knows them.
/// It stays usable: it can grow again, or be freed again harmlessly.
///
/// Params:
///   array = Paged array to finalize and free.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int();
/// assert(pushBack(array, 1));
/// free(array);
/// assert(size(array) == 0);
/// assert(capacity(array) == 0);
/// ---
void free(ref PagedArray array) @trusted {
	assert(validateInvariants(array), "free needs a valid array");

	endLifetimes(array, 0, array.count);
	foreach (i; 0 .. fp.dynarray.size(array.pages))
		cast(void) fp.pointer.allocator(array.pages[i], 0);
	fp.dynarray.free(array.pages);
	array.count = 0;

	assert(capacity(array) == 0, "a freed array has no pages");
	assert(validateInvariants(array), "free leaves the array valid");
}


// --- growth, access and removal ----------------------------------------------

/// Allocates pages until `wanted` elements fit.
/// Returns false if the allocator refused; pages obtained before the refusal are kept as capacity.
/// The page table grows first, so a `wanted` too large for any table fails before a page is allocated.
///
/// Params:
///   array = Paged array to allocate pages for.
///   wanted = Minimum element capacity to reserve.
///
/// Returns: True if enough pages were allocated, or false on refusal.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int(16);
/// scope(exit) free(array);
/// assert(reserve(array, 10));
/// assert(capacity(array) == 12);
/// assert(size(array) == 0);
/// ---
bool reserve(ref PagedArray array, size_t wanted) @trusted {
	assert(validateInvariants(array), "reserve needs a valid array");

	if (capacity(array) >= wanted) return true;
	if (wanted > size_t.max - (pageElements(array) - 1)) return false;
	immutable pageBytes = pageElements(array) * array.elementSize;
	immutable pagesNeeded = (wanted >> array.pageShift) + ((wanted & (pageElements(array) - 1)) != 0);
	immutable tableShort = pagesNeeded > fp.dynarray.capacity(array.pages);
	if (tableShort && fp.dynarray.reserveAtLeast(array.pages, pagesNeeded) is null) return false;
	while (capacity(array) < wanted) {
		ubyte* page = cast(ubyte*) fp.pointer.allocator(null, pageBytes);
		if (page is null) return false;
		// The table already has room, so this push cannot fail.
		cast(void) fp.dynarray.pushBack(array.pages, page);
	}

	assert(capacity(array) >= wanted, "enough pages are allocated");
	assert(capacity(array) - wanted < pageElements(array), "no more than one page's spare room is allocated");
	assert(validateInvariants(array), "reserve leaves the array valid");
	return true;
}

/// Appends `count` elements, which must be more than zero, and returns the first, or null (size unchanged) if the allocator refused or the size would overflow.
/// The new elements are only contiguous within a page.
/// When the array knows element lifetimes they start empty, as the convention requires; otherwise their bytes are whatever the page allocator handed back.
/// The `T` version leaves them empty for a type whose lifetime is not its bytes.
///
/// Params:
///   array = Paged array to extend.
///   count = Nonzero number of elements to append.
///
/// Returns: Pointer to the first appended element, or null on refusal or overflow.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int();
/// scope(exit) free(array);
/// int* first = grow!int(array, 3);
/// first[0] = 1;
/// assert(size(array) == 3);
/// assert(array[0] == 1);
/// assert(grow(array) is &array[3]);
/// ---
void* grow(ref PagedArray array, size_t count = 1) {
	assert(count > 0, "count must be positive");

	void* first = growRaw(array, count);
	if (first is null) return null;
	// These slots are now live, so they must read as empty rather than as the page's stale bytes.
	if (array.finalizer !is null) {
		for (size_t i = array.count - count; i < array.count; ++i)
			core.stdc.string.memset(cast(ubyte*) get(array, i), 0, array.elementSize);
	}
	return first;
}

/// Ditto, with `T.sizeof` required to equal the array's element size.
///
/// Params:
///   T = Element type matching `array.elementSize`.
///   array = Paged array to extend.
///   count = Nonzero number of elements to append.
///
/// Returns: Typed pointer to the first appended element, or null on refusal or overflow.
T* grow(T)(ref PagedArray array, size_t count = 1) @trusted {
	assert(T.sizeof == array.elementSize, "the element type matches the array's element size");
	assert(count > 0, "count must be positive");

	immutable before = array.count;
	void* slot = growRaw(array, count);
	// The array is unchanged, so the loop below would otherwise wipe live elements.
	if (slot is null) return null;
	// The new elements are not contiguous, so they cannot be zeroed in one pass.
	static if (!fp.lifecycle.isBitMoveable!T) {
		for (size_t i = array.count - count; i < array.count; ++i)
			fp.lifecycle.emptySlots(cast(T*) get(array, i), 1);
	}

	assert(array.count == before + count, "the array grew by exactly count");
	return cast(T*) slot;
}

/// Appends `value`, taking its lifetime over: the copy of it made for the call is left empty.
/// `T.sizeof` must equal the array's element size.
/// Returns false if the array could not grow, leaving it unchanged; the copy's lifetime is ended either way.
///
/// Params:
///   array = Paged array to append to.
///   value = Element moved into the new back slot.
///
/// Returns: True on success, or false if page allocation was refused.
///
/// Examples:
/// ---
/// PagedArrayOf!double array = create!double();
/// scope(exit) free(array);
/// assert(pushBack(array, 1.5));
/// assert(array[0] == 1.5);
/// ---
bool pushBack(T)(ref PagedArray array, T value) @trusted {
	assert(T.sizeof == array.elementSize, "the element type matches the array's element size");

	immutable before = array.count;
	void* slot = growRaw(array, 1);
	if (slot is null) {
		assert(array.count == before, "a refused push leaves the size alone");
		fp.lifecycle.endLifetime(value);
		return false;
	}
	fp.lifecycle.emptySlots(cast(T*) slot, 1);
	fp.lifecycle.moveInto(*cast(T*) slot, value);

	assert(array.count == before + 1, "the array grew by one");
	assert(slot is get(array, before), "the value landed in the new last slot");
	return true;
}

/// Ends the last `count` elements' lifetimes, one by default, `count` no greater than the size; their pages are kept for reuse (`shrinkToFit` releases them).
///
/// Params:
///   array = Paged array to pop elements from.
///   count = Number of trailing elements to remove (`<= size(array)`).
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int();
/// scope(exit) free(array);
/// assert(grow(array, 5) !is null);
/// removeLast(array, 3);
/// assert(size(array) == 2);
/// removeLast(array);
/// assert(size(array) == 1);
/// ---
void removeLast(ref PagedArray array, size_t count = 1) {
	assert(validateInvariants(array), "removeLast needs a valid array");
	assert(count <= array.count, "no more elements are removed than there are");

	immutable before = array.count;
	endLifetimes(array, array.count - count, array.count);
	array.count -= count;

	assert(array.count == before - count, "the array shrank by exactly count");
	assert(validateInvariants(array), "removeLast leaves the array valid");
}

/// Sets the size to 0 without releasing any page (see `shrinkToFit`), ending the elements' lifetimes.
///
/// Params:
///   array = Paged array to empty while retaining allocated pages.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int(16);
/// scope(exit) free(array);
/// assert(grow(array, 5) !is null);
/// clear(array);
/// assert(empty(array));
/// assert(capacity(array) == 8);
/// ---
void clear(ref PagedArray array) {
	assert(validateInvariants(array), "clear needs a valid array");

	immutable pages = capacity(array);
	endLifetimes(array, 0, array.count);
	array.count = 0;

	assert(capacity(array) == pages, "clearing keeps every page");
	assert(validateInvariants(array), "clear leaves the array valid");
}

/// Frees every page past the one holding the last element, so `capacity` drops to the fewest whole pages `size` needs; after `clear` it frees them all.
/// The elements that remain do not move.
/// The page table shrinks to match where the allocator allows; if it refuses, the table only keeps its spare slots, so this cannot fail.
///
/// Params:
///   array = Paged array whose unused trailing pages are freed.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int(16);
/// scope(exit) free(array);
/// assert(grow(array, 12) !is null);
/// removeLast(array, 10);
/// shrinkToFit(array);
/// assert(capacity(array) == 4);
/// assert(size(array) == 2);
/// ---
void shrinkToFit(ref PagedArray array) @trusted {
	assert(validateInvariants(array), "shrinkToFit needs a valid array");

	immutable needed = (array.count >> array.pageShift) + ((array.count & (pageElements(array) - 1)) != 0);
	immutable have = fp.dynarray.size(array.pages);
	foreach (i; needed .. have)
		cast(void) fp.pointer.allocator(array.pages[i], 0);
	if (needed == 0) {
		fp.dynarray.free(array.pages);
		assert(validateInvariants(array), "shrinkToFit leaves the array valid");
		return;
	}
	cast(void) fp.dynarray.removeLast(array.pages, have - needed);
	if (fp.dynarray.capacity(array.pages) > needed)
		cast(void) fp.dynarray.shrinkToFit(array.pages);

	assert(fp.dynarray.size(array.pages) == needed, "only the pages holding elements are kept");
	assert(validateInvariants(array), "shrinkToFit leaves the array valid");
}

/// Swaps two elements' bytes, which exchanges their lifetimes too since both are live.
/// Goes through a small stack buffer, so it never allocates and cannot fail, whatever the element size.
///
/// Params:
///   array = Paged array containing both elements.
///   first = Index of the first element.
///   second = Index of the second element.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int();
/// scope(exit) free(array);
/// assert(pushBack(array, 1));
/// assert(pushBack(array, 2));
/// swap(array, 0, 1);
/// assert(array[0] == 2);
/// assert(array[1] == 1);
/// ---
void swap(ref PagedArray array, size_t first, size_t second) @trusted {
	assert(headerValid(array), "swap needs an array with a valid header");
	assert(first < array.count, "the first index is within the array");
	assert(second < array.count, "the second index is within the array");

	if (first == second) return;
	ubyte* firstBytes = cast(ubyte*) get(array, first);
	ubyte* secondBytes = cast(ubyte*) get(array, second);
	ubyte[swapScratchBytes] scratch = void;
	size_t left = array.elementSize;
	while (left > 0) {
		immutable chunk = left < scratch.length ? left : scratch.length;
		core.stdc.string.memcpy(scratch.ptr, firstBytes, chunk);
		core.stdc.string.memcpy(firstBytes, secondBytes, chunk);
		core.stdc.string.memcpy(secondBytes, scratch.ptr, chunk);
		firstBytes += chunk;
		secondBytes += chunk;
		left -= chunk;
	}
}

/// A pointer to element `i`, which must be less than the size, and stays valid until the element is popped or the array is freed or shrunk past it.
///
/// Params:
///   array = Paged array to index.
///   i = Element index (`< size(array)`).
///
/// Returns: Pointer to element `i`.
///
/// Examples:
/// ---
/// PagedArray array = create(int.sizeof);
/// scope(exit) free(array);
/// assert(pushBack(array, 7));
/// assert(*cast(int*) get(array, 0) == 7);
/// ---
inout(void)* get(inout PagedArray array, size_t i) @trusted {
	assert(headerValid(array), "get needs an array with a valid header");
	assert(i < array.count, "the index is within the array");
	assert((i >> array.pageShift) < fp.dynarray.size(array.pages), "the index's page is allocated");

	return array.pages[i >> array.pageShift] + (i & (pageElements(array) - 1)) * array.elementSize;
}

// wrapper: the typed form of `get`, which checks the element size
/// Typed `get`, asserting `array.elementSize == T.sizeof`.
///
/// Params:
///   T = Element type stored in `array`.
///   array = Paged array to index.
///   i = Element index (`< size(array)`).
///
/// Returns: Pointer to element `i`.
///
/// Examples:
/// ---
/// PagedArray array = create(int.sizeof);
/// scope(exit) free(array);
/// assert(pushBack(array, 7));
/// assert(*fp.pagedarray.get!int(array, 0) == 7);
/// ---
inout(T)* get(T)(inout PagedArray array, size_t i) @trusted {
	assert(array.elementSize == T.sizeof, "paged array element size matches T");

	return cast(inout(T)*) get(array, i);
}


// --- queries -----------------------------------------------------------------

// wrapper: reads an internal field
/// The number of elements.
///
/// Params:
///   array = Paged array to query.
///
/// Returns: Number of live elements.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int();
/// scope(exit) free(array);
/// assert(pushBack(array, 1));
/// assert(pushBack(array, 2));
/// assert(size(array) == 2);
/// ---
size_t size(const PagedArray array) {
	assert(array.count <= capacity(array), "element count does not exceed page capacity");

	return array.count;
}

// wrapper: container vocabulary every reader knows
/// Whether the array holds no elements.
///
/// Params:
///   array = Paged array to query.
///
/// Returns: True if the array holds zero elements.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int();
/// scope(exit) free(array);
/// assert(empty(array));
/// assert(pushBack(array, 1));
/// assert(!empty(array));
/// ---
bool empty(const PagedArray array) {
	assert(array.count <= capacity(array), "element count does not exceed page capacity");

	return array.count == 0;
}

/// The number of elements storable without allocating another page.
///
/// Params:
///   array = Paged array to query.
///
/// Returns: Total element slots across all currently allocated pages.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int(16);
/// scope(exit) free(array);
/// assert(pushBack(array, 1));
/// assert(capacity(array) == 4);
/// ---
size_t capacity(const PagedArray array) @trusted {
	assert(array.pageShift < size_t.sizeof * 8, "page shift fits within size_t bit width");
	assert(fp.dynarray.validateInvariants(array.pages), "the page table is a well-formed dynarray");
	assert(fp.dynarray.size(array.pages) <= (size_t.max >> array.pageShift), "the element capacity fits a size_t");

	return fp.dynarray.size(array.pages) << array.pageShift;
}

/// Whether every invariant of `array` holds: non-zero element size, valid page shift and page table, every page allocated, and size within capacity.
///
/// Params:
///   array = Paged array to validate.
///
/// Returns: True if all page table, shift, and size invariants hold.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int(16);
/// scope(exit) free(array);
/// assert(validateInvariants(array));
/// ---
bool validateInvariants(const PagedArray array) @trusted {
	if (!headerValid(array)) return false;
	foreach (i; 0 .. fp.dynarray.size(array.pages))
		if (array.pages[i] is null) return false;
	return true;
}

/// The number of elements each page holds.
///
/// Params:
///   array = Paged array to query.
///
/// Returns: Power-of-two number of elements stored in each page.
///
/// Examples:
/// ---
/// PagedArrayOf!int array = create!int(16);
/// assert(pageElements(array) == 4);
/// ---
size_t pageElements(const PagedArray array) {
	assert(array.pageShift < size_t.sizeof * 8, "page shift fits within size_t bit width");

	return size_t(1) << array.pageShift;
}


// --- helpers -----------------------------------------------------------------

// The stack buffer `swap` exchanges elements through, a chunk at a time.
private enum size_t swapScratchBytes = 64;

private bool headerValid(const PagedArray array) @trusted {
	if (array.elementSize == 0 || array.pageShift >= size_t.sizeof * 8) return false;
	if (array.elementSize > size_t.max / (size_t(1) << array.pageShift)) return false;
	if (!fp.dynarray.validateInvariants(array.pages)) return false;
	immutable pageCount = fp.dynarray.size(array.pages);
	if (pageCount > (size_t.max >> array.pageShift)) return false;
	return array.count <= (pageCount << array.pageShift);
}

// Ends the lifetimes of elements `start` .. `end`, which are spread over pages.
private void endLifetimes(ref PagedArray array, size_t start, size_t end) @trusted {
	assert(start <= end, "start offset does not exceed end offset");
	assert(end <= array.count, "the range lies within the array");

	if (array.finalizer is null) return;
	for (size_t i = start; i < end; ++i) {
		ubyte* slot = cast(ubyte*) get(array, i);
		array.finalizer(cast(inout(ubyte)[]) slot[0 .. array.elementSize]);
	}
}

// Reserves and increments `array.count` by `count` without initializing the new slots; null, with the count unchanged, on refusal or overflow.
private void* growRaw(ref PagedArray array, size_t count) {
	assert(count > 0, "count must be positive");
	assert(array.elementSize > 0, "elements take up bytes");

	// A partly filled last page is already allocated, so elements fitting in its rest skip `reserve` and its page-table read.
	immutable offset = array.count & (pageElements(array) - 1);
	if (offset == 0 || count > pageElements(array) - offset) {
		if (count > size_t.max - array.count) return null;
		if (!reserve(array, array.count + count)) return null;
	}
	array.count += count;

	assert(array.count <= capacity(array), "element count does not exceed page capacity");
	return get(array, array.count - count);
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	private __gshared size_t finalizeCount;

	private struct Handle {
		int* data;

		void finalize() @nogc nothrow {
			if (data !is null) ++finalizeCount;
			data = null;
		}

		void moveTo(ref Handle destination) @nogc nothrow {
			destination.data = data;
			data = null;
		}
	}
}

@system unittest {
	// A single element larger than a page still gets a page of its own.
	PagedArray ints = create(int.sizeof);
	assert(pageElements(ints) == defaultPageBytes / int.sizeof, "a default page holds a page's worth of ints");
	PagedArray bytes = create(1, 100);
	assert(pageElements(bytes) == 128, "a page holds the fewest power of two elements filling the page bytes");
	PagedArray huge = create(5000);
	assert(pageElements(huge) == 1, "an element bigger than a page gets a page to itself");

	PagedArrayOf!long typed = create!long();
	PagedArray erased = create(long.sizeof);
	assert(typed.elementSize == erased.elementSize, "a typed array has its type's size");
	assert(pageElements(typed) == pageElements(erased), "typed and erased arrays page alike");

	// A query takes the array by value, so a temporary is a valid argument.
	static PagedArray handle(ref PagedArray array) { return array; }
	assert(size(handle(erased)) == 0, "a temporary can be queried for its size");
	assert(capacity(handle(erased)) == 0, "a temporary can be queried for its capacity");
	assert(empty(handle(ints)), "a temporary can be queried for emptiness");

	static struct Wider { align(2 * fp.pointer.maxAlignment) ubyte byte_; }
	static assert(!__traits(compiles, create!Wider()), "over-aligned element types are rejected");

	free(ints);
	free(bytes);
	free(huge);
	free(typed);
	free(erased);
	free(erased);
	assert(size(erased) == 0, "freeing twice is harmless");
}

@system unittest {
	// Four ints per page.
	auto array = create!int(16);
	scope(exit) free(array);
	assert(empty(array), "a new array is empty");
	assert(capacity(array) == 0, "a new array has no pages");

	foreach (i; 0 .. 10)
		assert(pushBack(array, cast(int) i), "pushing a small array succeeds");
	assert(size(array) == 10, "every push landed");
	assert(capacity(array) == 12, "three pages hold ten elements");
	foreach (i; 0 .. 10)
		assert(array[i] == i, "elements keep their order");

	const(PagedArrayOf!int)* constArray = &array;
	assert((*constArray)[9] == 9, "a const array indexes its elements");
	assert(*cast(const(int)*) get(*constArray, 3) == 3, "a const array gets its elements");

	int* first = &array[0];
	const int* ninth = &array[8];
	int* slots = grow!int(array, 3);
	assert(slots is &array[10], "grow returns the first new element");
	assert(capacity(array) == 16, "growing past a page adds a page");
	slots[0] = 100;
	assert(array[10] == 100, "writes through the returned pointer land in the array");
	assert(cast(int*) grow(array, 7) is &array[13], "untyped grow returns the first new element");
	assert(size(array) == 20, "growth added every element");
	assert(&array[0] is first, "growth never moves elements");

	shrinkToFit(array);
	assert(capacity(array) == 20, "a full array keeps every page");
	removeLast(array);
	assert(size(array) == 19, "removeLast removes one by default");
	removeLast(array, 10);
	assert(size(array) == 9, "removeLast removes count elements");
	shrinkToFit(array);
	assert(capacity(array) == 12, "shrinking keeps the pages holding elements");
	assert(fp.dynarray.capacity(array.pages) == 3, "shrinking shrinks the page table too");
	assert(&array[0] is first, "shrinking never moves elements");
	assert(&array[8] is ninth, "shrinking never moves elements");
	foreach (i; 0 .. 9)
		assert(array[i] == i, "shrinking keeps the elements");

	clear(array);
	assert(size(array) == 0, "a cleared array is empty");
	assert(capacity(array) == 12, "clearing keeps every page");
	assert(grow(array, 12) is &array[0], "growing into kept pages starts at element 0");
	assert(capacity(array) == 12, "growing into kept pages allocates nothing");

	clear(array);
	shrinkToFit(array);
	assert(capacity(array) == 0, "shrinking an empty array frees every page");
	assert(array.pages.isNull, "shrinking an empty array frees the page table");
	shrinkToFit(array);

	assert(pushBack(array, 5), "pushing after a full shrink succeeds");
	assert(array[0] == 5, "the pushed element is stored");
	assert(capacity(array) == 4, "one page is allocated again");
	first = &array[0];
	foreach (i; 0 .. 1000)
		assert(pushBack(array, cast(int) i), "pushing a small array succeeds");
	assert(&array[0] is first, "a thousand pushes never move the first element");
	assert(*first == 5, "the first element keeps its value");
	foreach (i; 0 .. 1000)
		assert(array[i + 1] == i, "elements keep their order across pages");

	// Larger than the scratch buffer, so the swap takes several passes.
	struct Big { ubyte[3 * swapScratchBytes + 8] data; }
	auto bigs = create!Big(1);
	scope(exit) free(bigs);

	Big left, right;
	left.data[] = 1;
	right.data[] = 2;
	assert(pushBack(bigs, left), "pushing a big element succeeds");
	assert(pushBack(bigs, right), "pushing a big element succeeds");

	swap(bigs, 0, 1);
	assert(bigs[0].data[0] == 2, "the swap moved the start of the second element");
	assert(bigs[0].data[$ - 1] == 2, "the swap moved the end of the second element");
	assert(bigs[1].data[0] == 1, "the swap moved the start of the first element");
	assert(bigs[1].data[$ - 1] == 1, "the swap moved the end of the first element");
	swap(bigs, 1, 1);
	assert(bigs[1].data[0] == 1, "swapping an element with itself changes nothing");
}

@system unittest {
	auto array = create!int(16);
	scope(exit) free(array);
	assert(pushBack(array, 7), "pushing a small array succeeds");

	assert(grow(array, size_t.max) is null, "a size that wraps is refused");
	assert(size(array) == 1, "a refused grow leaves the size alone");

	auto previous = fp.testing.limitAllocations();
	assert(grow(array, 100) is null, "growing past the page is refused");
	assert(size(array) == 1, "a refused grow leaves the size alone");
	// The rest of the first page needs no allocation.
	assert(grow!int(array, 2) is &array[1], "growing within the page succeeds without allocating");
	assert(grow(array, 2) is null, "growing past the page is refused");
	fp.testing.restoreAllocator(previous);
	assert(size(array) == 3, "only the in-page growth landed");
	assert(capacity(array) == 4, "no page was added");
	assert(array[0] == 7, "refusals leave the elements alone");

	// Fill every page and the page table's spare slots, so the next element needs a new page and a bigger table.
	while (fp.dynarray.size(array.pages) < fp.dynarray.capacity(array.pages))
		assert(grow(array, pageElements(array)) !is null, "filling the page table succeeds");
	if (size(array) < capacity(array))
		assert(grow(array, capacity(array) - size(array)) !is null, "filling the last page succeeds");
	immutable filled = size(array);
	immutable pagesBefore = fp.dynarray.size(array.pages);
	previous = fp.testing.limitAllocations();
	// Refused at the table, before any page is allocated.
	assert(!pushBack(array, 8), "a push needing a bigger table is refused");
	fp.testing.restoreAllocator(previous);
	assert(size(array) == filled, "a refused push leaves the size alone");
	assert(fp.dynarray.size(array.pages) == pagesBefore, "a refused push allocates no page");

	// The table is sized first, so an impossible reservation fails at once instead of allocating pages until memory runs out.
	assert(!reserve(array, size_t.max), "an impossible reservation is refused");
	assert(fp.dynarray.size(array.pages) == pagesBefore, "an impossible reservation allocates no page");

	removeLast(array, filled - 2);
	immutable tableCapacity = fp.dynarray.capacity(array.pages);
	previous = fp.testing.limitAllocations();
	shrinkToFit(array);
	fp.testing.restoreAllocator(previous);
	assert(capacity(array) == 4, "shrinking frees pages even when the table cannot shrink");
	assert(fp.dynarray.capacity(array.pages) == tableCapacity, "a refused table shrink keeps the table");
	assert(size(array) == 2, "shrinking keeps the elements");
	assert(array[0] == 7, "shrinking keeps the elements' values");
}

@system unittest {
	static assert(!fp.lifecycle.isBitMoveable!Handle, "a type with hooks has a lifetime");

	// Two elements per page.
	PagedArrayOf!Handle array = create!Handle(2 * Handle.sizeof);
	scope(exit) free(array);
	finalizeCount = 0;

	assert(pushBack(array, Handle(cast(int*) 1)), "pushing a small array succeeds");
	assert(pushBack(array, Handle(cast(int*) 2)), "pushing a small array succeeds");
	assert(size(array) == 2, "both pushes landed");
	assert(array[1].data == cast(int*) 2, "the second push is last");
	assert(finalizeCount == 0, "pushing ends nothing");

	// The popped slot is empty, and past the size to read.
	removeLast(array, 1);
	assert(finalizeCount == 1, "popping ended the element");

	assert(pushBack(array, Handle(cast(int*) 3)), "pushing into the freed slot succeeds");
	swap(array, 0, 1);
	assert(array[0].data == cast(int*) 3, "swapping exchanged the elements");
	assert(array[1].data == cast(int*) 1, "swapping exchanged the elements");

	clear(array);
	assert(finalizeCount == 3, "clearing ended both elements");
	assert(empty(array), "a cleared array is empty");

	// The cleared slots are empty, so growing into them and freeing ends nothing.
	assert(grow!Handle(array, 3) !is null, "growing into kept pages succeeds");
	assert(array[0].data is null, "grown slots start empty");
	assert(array[2].data is null, "grown slots start empty");
	free(array);
	assert(finalizeCount == 3, "freeing empty slots ends nothing");

	// A refused grow leaves the array alone, rather than emptying the slots the count it did not reach would have covered.
	auto rationed = fp.testing.limitAllocations(0);
	assert(grow!Handle(array, 3) is null, "growing a freed array is refused with no allocation allowed");
	assert(empty(array), "a refused grow leaves the array empty");
	fp.testing.restoreAllocator(rationed);
	assert(pushBack(array, Handle(cast(int*) 4)), "pushing with allocation allowed succeeds");
	assert(array[0].data == cast(int*) 4, "the pushed element is stored");

	// Untyped `grow` on an array that knows lifetimes starts its new slots empty, so freeing cannot end a lifetime that never began.
	finalizeCount = 0;
	const dirty = fp.dynarray.beginDirtyAllocator();
	scope(exit) fp.dynarray.endDirtyAllocator(dirty);
	PagedArrayOf!Handle raw = create!Handle(2 * Handle.sizeof);
	assert(grow(raw, 3) !is null, "growing a new array succeeds");
	assert(size(raw) == 3, "growing added every element");
	assert(raw[0].data is null, "new slots read as empty, not as the allocator's bytes");
	assert(raw[2].data is null, "new slots read as empty, not as the allocator's bytes");
	free(raw);
	assert(finalizeCount == 0, "freeing empty slots ends nothing");

	// A refused append ends the value's lifetime, since the call took it over.
	finalizeCount = 0;
	PagedArrayOf!Handle tight = create!Handle(2 * Handle.sizeof);
	assert(pushBack(tight, Handle(cast(int*) 5)), "pushing a small array succeeds");
	assert(pushBack(tight, Handle(cast(int*) 6)), "pushing a small array succeeds");
	rationed = fp.testing.limitAllocations(0);
	assert(!pushBack(tight, Handle(cast(int*) 7)), "a push needing a new page is refused");
	assert(finalizeCount == 1, "the refused value was ended");
	fp.testing.restoreAllocator(rationed);
	free(tight);
	assert(finalizeCount == 3, "freeing ended the two stored elements");
}

@system unittest {
	// Seeded random operations against a dynarray model with random allocation refusals.
	static import fp.algorithms;
	foreach (ulong seed; 1 .. 5) {
		auto random = fp.algorithms.createRandom(seed);
		auto paged = create!int(16);
		scope(exit) free(paged);
		fp.dynarray.DynamicArray!int model;
		scope(exit) fp.dynarray.free(model);
		foreach (step; 0 .. 400) {
			immutable operation = fp.algorithms.randomBelow(random, 5);
			immutable refuse = fp.algorithms.randomBelow(random, 8) == 0;
			const previous = refuse ? fp.testing.limitAllocations(fp.algorithms.randomBelow(random, 2)) : fp.pointer.allocator;
			if (operation < 2) {
				immutable value = cast(int) fp.algorithms.randomBelow(random, 1000);
				if (pushBack!int(paged, value)) assert(fp.dynarray.pushBack!int(model, value), "the model takes what the array took");
			} else if (operation == 2 && size(paged) > 0) {
				immutable drop = 1 + fp.algorithms.randomBelow(random, size(paged) < 5 ? size(paged) : 5);
				removeLast(paged, drop);
				cast(void) fp.dynarray.removeLast(model, drop);
			} else if (operation == 3 && size(paged) > 1) {
				immutable first = fp.algorithms.randomBelow(random, size(paged));
				immutable second = fp.algorithms.randomBelow(random, size(paged));
				swap(paged, first, second);
				fp.dynarray.swapRange(model, first, second, first == second ? 0 : 1);
			} else if (operation == 4) {
				shrinkToFit(paged);
			}
			if (refuse) fp.testing.restoreAllocator(previous);
			assert(validateInvariants(paged), "the array stays consistent");
			assert(size(paged) == fp.dynarray.size(model), "the array holds as many elements as the model");
			foreach (i; 0 .. size(paged))
				assert(paged[i] == model[i], "every element matches the model");
		}
	}
}
