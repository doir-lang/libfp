/// Growable contiguous arrays on top of `fp.pointer`.
/// A `DynamicArray!T` is a one-word handle around a fat `T*` whose header also records its capacity.
/// A default-initialized `DynamicArray!T` is an empty array ready to grow; release it explicitly with `scope(exit) free(array)`.
///
/// Elements are copied, moved and ended by `fp.lifecycle`'s convention, so a dynarray of elements with lifetimes ends them when it is freed, cleared, shrunk or has elements removed; element types whose lifetime is their bytes still move with `memcpy`.
/// `DynamicArray!T` declares `fp.lifecycle` hooks (`finalize`, `moveTo`, `copyTo`, `equal`, `contentHash`), so nested dynarrays and structs holding a `DynamicArray!T` manage their elements automatically.
///
/// Every function that can allocate reports a refused allocation, or a size whose byte count would overflow, by returning null, an empty `DynamicArray!T`, or false, and leaves the array as it was.
/// The exception is an element copy refused partway, which `cloneTo` and `concatenate` document.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// foreach (i; 0 .. 4)
/// 	assert(array.pushBack(i));
/// assert(array.size == 4);
/// assert(array[3] == 3);
/// ---
module fp.dynarray;

static import core.stdc.string;
static import fp.algorithms;
static import fp.lifecycle;
static import fp.pointer;


// --- public types ------------------------------------------------------------

/// A one-word handle to a growable fat-pointer array of `T`.
/// Copying it copies the handle; use `clone` or `cloneTo` for a deep copy, and `scope(exit) free(array)` to release it.
///
/// Params:
///   T = Element type stored in the array.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// assert(array.isNull);
/// assert(array.empty);
/// assert(array.pushBack(7));
/// assert(array[0] == 7);
/// assert(array[0 .. $] == [7]);
/// ---
struct DynamicArray(T) {
	T* ptr = null; /// The element storage, or null when unallocated.

	// wrapper: typed handle null predicate
	/// Whether the array has no allocation yet.
	///
	/// Returns: True if `ptr` is null (no allocation).
	@property bool isNull() const { return ptr is null; }

	/// Element indexing, slicing, `$`, and `fp.lifecycle` hooks.
	/// `copyTo` frees what `destination` held first, and on refusal leaves it null; `destination` must not be this array or share its allocation.
	///
	/// Params:
	///   i = Element index.
	///
	/// Returns: Reference to element `i`.
	///
	/// Examples:
	/// ---
	/// DynamicArray!int array;
	/// scope(exit) array.finalize();
	/// assert(pushBack(array, 10));
	/// assert(pushBack(array, 20));
	/// assert(array[0] == 10);
	/// assert(array[0 .. $] == [10, 20]);
	/// ---
	ref inout(T) opIndex(size_t i) inout @trusted {
		assert(i < fp.dynarray.size(this), "index or range is within container bounds");

		return ptr[i];
	}

	/// Ditto
	inout(T)[] opSlice() inout @trusted { return fp.dynarray.slice(this); }

	/// Ditto
	///
	/// Params:
	///   start = Start index.
	///   end = Exclusive end index.
	///
	/// Returns: Sub-slice of elements.
	inout(T)[] opSlice(size_t start, size_t end) inout @trusted {
		assert(start <= end, "start offset does not exceed end offset");
		assert(end <= fp.dynarray.size(this), "index or range is within container bounds");

		return ptr[start .. end];
	}

	/// Ditto
	size_t opDollar() const { return fp.dynarray.size(this); }

	// wrapper: fp.lifecycle hook that names `free` for this handle
	/// Ditto
	void finalize() @nogc nothrow { fp.dynarray.free(this); }

	/// Ditto
	///
	/// Params:
	///   destination = Destination array.
	void moveTo(ref DynamicArray!T destination) @nogc nothrow {
		assert(destination.ptr is null || destination.ptr !is ptr, "cannot move container onto itself");

		destination.ptr = ptr;
		ptr = null;
	}

	/// Ditto
	///
	/// Params:
	///   destination = Destination array, freed first.
	///
	/// Returns: True on success, or false on refusal leaving `destination` null.
	bool copyTo(ref DynamicArray!T destination) @nogc nothrow {
		assert(destination.ptr is null || destination.ptr !is ptr, "cannot copy container onto a handle to the same allocation");

		fp.dynarray.free(destination);
		if (ptr is null) return true;
		destination = fp.dynarray.clone(this);
		return destination.ptr !is null;
	}

	/// Ditto
	///
	/// Params:
	///   first = First array.
	///   second = Second array.
	///
	/// Returns: True if `first` and `second` have equal elements.
	static bool equal()(ref const DynamicArray!T first, ref const DynamicArray!T second) @nogc nothrow {
		if (first.ptr is second.ptr) return true;

		const(T)[] ours = fp.dynarray.slice(first);
		const(T)[] theirs = fp.dynarray.slice(second);
		if (ours.length != theirs.length) return false;
		foreach (i; 0 .. ours.length)
			if (!fp.lifecycle.equal(ours[i], theirs[i])) return false;
		return true;
	}

	/// Ditto
	///
	/// Params:
	///   array = Target array.
	///
	/// Returns: Hash of the elements.
	static size_t contentHash()(ref const DynamicArray!T array) @nogc nothrow {
		ulong hash = fp.algorithms.chainStart;
		foreach (ref element; fp.dynarray.slice(array))
			hash = fp.algorithms.combine(hash, fp.lifecycle.contentHash(element));
		return cast(size_t) hash;
	}
}

/// Whether `cloneTo` reserves the source's spare capacity in the destination too, or only room for the source's elements.
/// Neither reduces a destination's capacity; `shrinkToFit` does that.
enum ShrinkPolicy : ubyte {
	keepCapacity, /// Make the destination's capacity at least `capacity(source)`.
	shrinkToFit, /// Make the destination's capacity at least `size(source)`, reserving none of `source`'s spare capacity.
}

@nogc nothrow:


// --- creation, cloning and freeing -------------------------------------------

/// Allocates a dynarray of `targetSize` uninitialized elements, or empty ones when the element type has a lifetime, with no spare capacity.
/// Returns a null `DynamicArray!T` if the allocator refused.
/// A `targetSize` of 0 still allocates room for one element, so the result is a valid empty dynarray rather than null.
///
/// Params:
///   T = Element type.
///   targetSize = Initial element count to allocate.
///
/// Returns: Newly allocated `DynamicArray!T`, or a null handle on refusal or overflow.
///
/// Examples:
/// ---
/// auto array = create!int(3);
/// scope(exit) free(array);
/// assert(size(array) == 3);
/// assert(capacity(array) == 3);
///
/// auto emptyArray = create!int(0);
/// scope(exit) free(emptyArray);
/// assert(size(emptyArray) == 0);
/// assert(capacity(emptyArray) == 1);
/// ---
DynamicArray!T create(T)(size_t targetSize) {
	DynamicArray!T array;
	if (growToSize(array, targetSize) is null) return DynamicArray!T.init;

	assert(valid(array), "a created array is a live dynarray");
	assert(validateInvariants(array), "create leaves the array valid");
	assert(size(array) == targetSize, "array reached target size");
	return array;
}

/// Copies `source`'s elements into `destination`, with capacity for at least `source`'s capacity, or only for its elements under `ShrinkPolicy.shrinkToFit`.
/// Elements `destination` held past `source`'s size are dropped, their lifetimes ended.
/// Returns false if `destination` could not be sized to hold them, leaving it unchanged, or one of the copies was refused, leaving `destination` empty.
///
/// Params:
///   T = Element type.
///   destination = Array overwritten with copies of `source`'s elements.
///   source = Array whose elements are copied.
///   shrink = Whether to reserve `source`'s spare capacity in `destination` as well.
///
/// Returns: True on success, or false if allocation or an element copy failed.
///
/// Examples:
/// ---
/// DynamicArray!int source;
/// scope(exit) free(source);
/// assert(reserve(source, 10) !is null);
/// assert(pushBack(source, 1));
///
/// DynamicArray!int destination;
/// scope(exit) free(destination);
/// assert(cloneTo(destination, source));
/// assert(size(destination) == 1);
/// assert(capacity(destination) == 10);
/// ---
bool cloneTo(T)(ref DynamicArray!T destination, const DynamicArray!T source, ShrinkPolicy shrink = ShrinkPolicy.keepCapacity) @trusted {
	assert(validateInvariants(destination), "cloneTo needs a valid destination");
	assert(validateInvariants(source), "cloneTo needs a valid source");

	immutable sourceSize = size(source);
	immutable sourceCapacity = capacity(source);
	immutable reserveSpare = shrink == ShrinkPolicy.keepCapacity && sourceCapacity > sourceSize;
	immutable wantedCapacity = reserveSpare ? sourceCapacity : sourceSize;

	if (destination.ptr is source.ptr) {
		if (reserve(destination, wantedCapacity) is null) return false;
		return true;
	}

	immutable previousSize = headerOf(destination.ptr).base.size;
	if (growToSize(destination, wantedCapacity) is null) return false;
	if (previousSize > sourceSize)
		fp.lifecycle.endLifetimes(destination.ptr + sourceSize, previousSize - sourceSize);
	headerOf(destination.ptr).base.size = sourceSize;

	if (!fp.lifecycle.copyRange(destination.ptr, cast(T*) source.ptr, sourceSize)) {
		fp.lifecycle.endLifetimes(destination.ptr, sourceSize);
		headerOf(destination.ptr).base.size = 0;
		return false;
	}

	assert(validateInvariants(destination), "cloneTo leaves the destination valid");
	assert(size(destination) == sourceSize, "the destination holds exactly the source's elements");
	return true;
}

/// Copies every element of slice `source` into `destination`, sizing `destination` to at least `source.length`.
/// `source` may view `destination`'s own elements; `destination` is then narrowed to them in place, which cannot fail.
/// Returns false if `destination` could not grow, leaving it unchanged, or an element copy was refused, leaving `destination` empty.
///
/// Params:
///   destination = Array overwritten with copies of `source`'s elements.
///   source = Slice whose elements are copied (may view `destination`).
///
/// Returns: True on success, or false if allocation or an element copy failed.
///
/// Examples:
/// ---
/// DynamicArray!int destination;
/// scope(exit) free(destination);
/// int[3] values = [1, 2, 3];
/// assert(cloneTo(destination, values[]));
/// assert(slice(destination) == [1, 2, 3]);
/// assert(cloneTo(destination, destination[1 .. 3]));
/// assert(slice(destination) == [2, 3]);
/// ---
bool cloneTo(T)(ref DynamicArray!T destination, const(T)[] source) @trusted {
	assert(validateInvariants(destination), "cloneTo needs a valid destination");

	if (overlaps(destination.ptr, source)) {
		keepOnly(destination, source.ptr - destination.ptr, source.length);
		return true;
	}

	immutable previousSize = headerOf(destination.ptr).base.size;
	if (growToSize(destination, source.length) is null) return false;
	if (previousSize > source.length)
		fp.lifecycle.endLifetimes(destination.ptr + source.length, previousSize - source.length);
	headerOf(destination.ptr).base.size = source.length;

	if (!fp.lifecycle.copyRange(destination.ptr, cast(T*) source.ptr, source.length)) {
		fp.lifecycle.endLifetimes(destination.ptr, source.length);
		headerOf(destination.ptr).base.size = 0;
		return false;
	}

	assert(validateInvariants(destination), "cloneTo leaves the destination valid");
	assert(size(destination) == source.length, "the destination holds exactly the source's elements");
	return true;
}

/// A new dynarray holding a copy of `source`'s elements and no spare capacity, or null if `source` is null or the allocator refused.
///
/// Params:
///   T = Element type.
///   source = Array to deep-copy.
///
/// Returns: Newly allocated copy of `source`, or a null handle if `source` is null or allocation failed.
///
/// Examples:
/// ---
/// DynamicArray!int source;
/// scope(exit) free(source);
/// assert(pushBack(source, 5));
///
/// auto copy = clone(source);
/// scope(exit) free(copy);
/// assert(copy.ptr !is source.ptr);
/// assert(size(copy) == 1);
/// assert(copy[0] == 5);
/// ---
DynamicArray!T clone(T)(const DynamicArray!T source) {
	assert(validateInvariants(source), "clone needs a valid source");

	if (source.ptr is null) return DynamicArray!T.init;

	DynamicArray!T result;
	if (!cloneTo(result, source, ShrinkPolicy.shrinkToFit)) {
		free(result);
		return DynamicArray!T.init;
	}

	assert(validateInvariants(result), "clone leaves the result valid");
	assert(size(result) == size(source), "the clone holds as many elements as the source");
	assert(capacity(result) == size(source) || size(source) == 0, "a clone has no spare capacity");
	return result;
}

/// Frees `array`, ending the lifetimes of its elements first.
/// The `ref` overload also sets `array.ptr` to null.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to finalize and release.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// assert(pushBack(array, 1));
/// free(array);
/// assert(array.isNull);
/// ---
void free(T)(ref DynamicArray!T array) @trusted {
	free(cast(const DynamicArray!T) array);
	array.ptr = null;
}

/// Ditto
///
/// Params:
///   T = Element type.
///   array = Dynamic array to finalize and release.
void free(T)(const DynamicArray!T array) @trusted {
	if (array.ptr is null) return;
	assert(validateInvariants(array), "free needs a valid array");

	fp.lifecycle.endLifetimes(cast(T*) array.ptr, size(array));
	cast(void) fp.pointer.allocator(headerOf(array.ptr), 0);
}


// --- queries -----------------------------------------------------------------

/// Whether `array` holds a live dynarray allocation (as opposed to null or another fat pointer kind).
///
/// Params:
///   T = Element type.
///   array = Dynamic array handle to check.
///
/// Returns: True if `array` points to a live dynarray allocation.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// assert(!array.valid);
/// assert(array.pushBack(1));
/// assert(array.valid);
/// ---
bool valid(T)(const DynamicArray!T array) @trusted {
	// The tag check reads only the shared 16-byte header: this module's is larger and would overrun a fat pointer that is not a dynarray.
	return fp.pointer.valid(array.ptr) && fp.pointer.headerOf(array.ptr).type == fp.pointer.PointerType.dynarray;
}

/// Whether `array` satisfies every dynarray invariant: unallocated (null), or a live dynarray with positive capacity and size within capacity.
///
/// Params:
///   T = Element type.
///   array = Dynamic array handle to validate.
///
/// Returns: True if `array` is null or satisfies all dynarray invariants.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// assert(array.validateInvariants);
/// assert(array.pushBack(1));
/// assert(array.validateInvariants);
/// ---
bool validateInvariants(T)(const DynamicArray!T array) @trusted {
	if (array.ptr is null) return true;
	if (!valid(array)) return false;

	const Header* header = headerOf(array.ptr);
	return header.capacity > 0 && header.base.size <= header.capacity;
}

// wrapper: checks the handle's invariants before reading the shared fat-pointer size
/// The number of elements stored in `array`.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to query.
///
/// Returns: Number of live elements in `array`, or 0 when null.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// assert(array.size == 0);
/// assert(array.pushBack(1));
/// assert(array.size == 1);
/// ---
size_t size(T)(const DynamicArray!T array) {
	assert(validateInvariants(array), "size needs a valid array");

	return fp.pointer.size(array.ptr);
}

// wrapper: container vocabulary every reader knows
/// Whether `array` holds no elements.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to query.
///
/// Returns: True if `array` holds zero elements.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// assert(array.empty);
/// assert(array.pushBack(1));
/// assert(!array.empty);
/// ---
bool empty(T)(const DynamicArray!T array) {
	return size(array) == 0;
}

/// The number of elements `array` can hold without reallocating.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to query.
///
/// Returns: Maximum elements `array` can hold without reallocating, or 0 when null.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// assert(array.capacity == 0);
/// assert(array.reserve(8) !is null);
/// assert(array.capacity == 8);
/// assert(array.size == 0);
/// ---
size_t capacity(T)(const DynamicArray!T array) @trusted {
	if (!valid(array)) return 0;

	const Header* header = headerOf(array.ptr);

	assert(header.capacity >= header.base.size, "a live array's capacity covers its size");
	assert(header.capacity > 0, "a live array has room for at least one element");
	return header.capacity;
}

// wrapper: checks the handle's invariants before finding the shared fat-pointer back
/// A pointer to the last element of `array` (or `array.ptr` when empty).
///
/// Params:
///   T = Element type.
///   array = Dynamic array to index.
///
/// Returns: Pointer to the last element, or `array.ptr` when empty.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// assert(array.pushBack(3));
/// assert(array.pushBack(9));
/// assert(*array.back == 9);
/// ---
inout(T)* back(T)(inout DynamicArray!T array) @trusted {
	assert(validateInvariants(array), "back needs a valid array");

	return fp.pointer.back(array.ptr);
}

/// A non-owning D slice over all elements of `array`.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to view.
///
/// Returns: Non-owning slice over all elements of `array`.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// assert(array.pushBack(1));
/// assert(array.pushBack(2));
/// assert(array.slice == [1, 2]);
/// ---
inout(T)[] slice(T)(inout DynamicArray!T array) @trusted {
	assert(validateInvariants(array), "slice needs a valid array");

	return array.ptr[0 .. fp.pointer.size(array.ptr)];
}


// --- growth and insertion ----------------------------------------------------

/// Makes room for at least `targetSize` elements without changing the size.
/// Returns null if the allocator refused or `targetSize` elements' byte count would overflow, leaving `array` unchanged.
/// A `targetSize` of 0 returns `array.ptr`, though a null `array` still gets a one-element allocation, which can be refused.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to reserve capacity in.
///   targetSize = Minimum capacity in elements.
///
/// Returns: Pointer to element `targetSize - 1` (or `array.ptr` if 0), or null on refusal or overflow.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// assert(reserve(array, 100) !is null);
/// assert(capacity(array) == 100);
/// assert(size(array) == 0);
/// assert(reserve(array, 0) is array.ptr);
/// ---
T* reserve(T)(ref DynamicArray!T array, size_t targetSize) {
	assert(validateInvariants(array), "reserve needs a valid array");

	immutable before = size(array);
	T* last = maybeGrow(array.ptr, targetSize, GrowthPolicy.keepSize, CapacityPolicy.exact);

	assert(validateInvariants(array), "reserve leaves the array valid");
	assert(last is null || capacity(array) >= targetSize, "successful reservation meets target capacity");
	assert(size(array) == before, "array size is unchanged");
	return last;
}

/// Ensures capacity for at least `targetSize` elements, rounding any reallocation up to a power of two.
/// Returns a pointer to element `targetSize - 1` (or `array.ptr` when `targetSize` is 0), or null on refusal or overflow, leaving `array` unchanged.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to reserve capacity in.
///   targetSize = Minimum capacity in elements, rounded up to a power of two on growth.
///
/// Returns: Pointer to element `targetSize - 1` (or `array.ptr` if 0), or null on refusal or overflow.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// assert(reserveAtLeast(array, 100) !is null);
/// assert(capacity(array) == 128);
/// assert(size(array) == 0);
/// ---
T* reserveAtLeast(T)(ref DynamicArray!T array, size_t targetSize) {
	assert(validateInvariants(array), "reserveAtLeast needs a valid array");

	immutable before = size(array);
	T* last = maybeGrow(array.ptr, targetSize, GrowthPolicy.keepSize, CapacityPolicy.powerOfTwo);

	assert(validateInvariants(array), "reserveAtLeast leaves the array valid");
	assert(last is null || capacity(array) >= targetSize, "successful reservation meets target capacity");
	assert(size(array) == before, "array size is unchanged");
	return last;
}

/// Grows `array` to at least `targetSize` elements, never shrinking it (`resize` shrinks as well), reallocating to exactly `targetSize` if needed.
/// New elements are uninitialized, or empty when the element type has a lifetime.
/// Returns a pointer to element `targetSize - 1`, `array.ptr` when `targetSize` is 0, or null on refusal or overflow, leaving `array` unchanged.
/// A `targetSize` of 0 on a null `array` still makes a one-element allocation, which can be refused.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to grow.
///   targetSize = Minimum resulting element count.
///
/// Returns: Pointer to element `targetSize - 1` (or `array.ptr` if 0), even when the array was already longer; or null on refusal or overflow.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// int* last = growToSize(array, 5);
/// assert(last is array.ptr + 4);
/// assert(size(array) == 5);
/// assert(capacity(array) == 5);
/// assert(growToSize(array, 0) is array.ptr);
/// ---
T* growToSize(T)(ref DynamicArray!T array, size_t targetSize) {
	assert(validateInvariants(array), "growToSize needs a valid array");

	immutable before = size(array);
	immutable expected = before > targetSize ? before : targetSize;
	T* last = maybeGrow(array.ptr, targetSize, GrowthPolicy.extendSize, CapacityPolicy.exact);

	assert(validateInvariants(array), "growToSize leaves the array valid");
	assert(last is null || size(array) == expected, "growing never shrinks and reaches the target");
	assert(last !is null || size(array) == before, "refused growth leaves array size unchanged");
	return last;
}

/// Sets the size of `array` to exactly `targetSize`: shrinking ends dropped elements' lifetimes and keeps capacity; growing behaves like `growToSize`, including its one-element allocation for a null `array` and a `targetSize` of 0.
/// Returns a pointer to element `targetSize - 1`, `array.ptr` when `targetSize` is 0, or null on refusal or overflow, leaving `array` unchanged.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to resize.
///   targetSize = Exact resulting element count.
///
/// Returns: Pointer to element `targetSize - 1` (or `array.ptr` if 0), or null on refusal or overflow.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// assert(resize(array, 5) is array.ptr + 4);
/// assert(size(array) == 5);
/// assert(resize(array, 2) is array.ptr + 1);
/// assert(size(array) == 2);
/// assert(capacity(array) == 5);
/// assert(resize(array, 0) is array.ptr);
/// assert(size(array) == 0);
/// ---
T* resize(T)(ref DynamicArray!T array, size_t targetSize) {
	assert(validateInvariants(array), "resize needs a valid array");

	immutable current = size(array);
	if (targetSize >= current) return growToSize(array, targetSize);

	cast(void) removeLast(array, current - targetSize);

	assert(validateInvariants(array), "resize leaves the array valid");
	assert(size(array) == targetSize, "array reached target size");
	return targetSize == 0 ? array.ptr : array.ptr + targetSize - 1;
}

/// Appends `toAdd` uninitialized elements, rounding any reallocation up to a power of two.
/// Returns a pointer to the new last element, or null on refusal or overflow, leaving `array` unchanged.
/// With `toAdd` 0 nothing is appended, leaving a null `array` null and otherwise returning the last element.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to extend.
///   toAdd = Number of elements to append.
///
/// Returns: Pointer to the new last element (or `array.ptr` if empty), or null on refusal or overflow.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// int* last = grow(array, 3);
/// *last = 9;
/// assert(size(array) == 3);
/// assert(array[2] == 9);
/// assert(grow(array, 0) is array.ptr + 2);
/// ---
T* grow(T)(ref DynamicArray!T array, size_t toAdd) {
	assert(validateInvariants(array), "grow needs a valid array");

	immutable before = size(array);
	if (toAdd > size_t.max - before) return null;
	immutable newSize = before + toAdd;
	if (newSize == 0) return array.ptr;

	T* last = maybeGrow(array.ptr, newSize, GrowthPolicy.extendSize, CapacityPolicy.powerOfTwo);

	assert(validateInvariants(array), "grow leaves the array valid");
	assert(last is null || size(array) == newSize, "the array grew by exactly toAdd");
	assert(last !is null || size(array) == before, "refused growth leaves array size unchanged");
	return last;
}

/// Appends `value`, taking its lifetime over: the copy made for the call is left empty.
/// Returns false if the array could not grow, leaving it unchanged; `value`'s lifetime is ended either way.
///
/// Params:
///   array = Dynamic array to append to.
///   value = Element moved into the new back slot.
///
/// Returns: True on success, or false if the array could not grow.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// assert(array.pushBack(1));
/// assert(array.pushBack(2));
/// assert(array.slice == [1, 2]);
/// ---
bool pushBack(T)(ref DynamicArray!T array, T value) {
	assert(validateInvariants(array), "pushBack needs a valid array");

	immutable before = size(array);
	T* slot = maybeGrow(array.ptr, before + 1, GrowthPolicy.extendSize, CapacityPolicy.powerOfTwo);
	if (slot is null) {
		assert(size(array) == before, "array size is unchanged");
		fp.lifecycle.endLifetime(value);
		return false;
	}
	fp.lifecycle.moveInto(*slot, value);

	assert(validateInvariants(array), "pushBack leaves the array valid");
	assert(size(array) == before + 1, "array size increased by one");
	assert(slot is array.ptr + before, "the value landed in the new last slot");
	return true;
}

/// Inserts `count` elements before element `position`, uninitialized for bit-moveable types and empty otherwise.
/// `count` must be greater than zero and `position` no greater than the size.
/// Returns a pointer to the first inserted slot, or null if the array could not grow, leaving it unchanged.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to insert slots into.
///   position = Index before which the new slots are inserted (`<= size(array)`).
///   count = Nonzero number of slots to insert.
///
/// Returns: Pointer to the first inserted slot, or null on refusal or overflow.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// assert(pushBack(array, 1));
/// assert(pushBack(array, 4));
/// int* gap = insertUninitialized(array, 1, 2);
/// gap[0] = 2;
/// gap[1] = 3;
/// assert(slice(array) == [1, 2, 3, 4]);
/// ---
T* insertUninitialized(T)(ref DynamicArray!T array, size_t position, size_t count) @trusted {
	assert(validateInvariants(array), "insertUninitialized needs a valid array");
	assert(count > 0, "count must be positive");
	assert(position <= size(array), "index or range is within container bounds");

	immutable before = size(array);
	if (count > size_t.max - before) return null;
	immutable newSize = before + count;
	if (maybeGrow(array.ptr, newSize, GrowthPolicy.extendSize, CapacityPolicy.powerOfTwo) is null) return null;

	ubyte* raw = cast(ubyte*) array.ptr;
	ubyte* oldStart = raw + position * T.sizeof;
	ubyte* newStart = oldStart + count * T.sizeof;
	immutable bytesToMove = (raw + newSize * T.sizeof) - newStart;

	static if (fp.lifecycle.isBitMoveable!T) {
		core.stdc.string.memmove(newStart, oldStart, bytesToMove);
	} else {
		for (size_t i = newSize - count; i > position; --i)
			fp.lifecycle.moveInto(array.ptr[i - 1 + count], array.ptr[i - 1]);
		fp.lifecycle.emptySlots(array.ptr + position, count);
	}

	assert(validateInvariants(array), "insertUninitialized leaves the array valid");
	assert(size(array) == newSize, "the array grew by exactly count");
	return cast(T*) oldStart;
}

/// Inserts `value` before element `position`.
/// Returns false if the array could not grow, leaving it unchanged; `value`'s lifetime is taken over either way.
///
/// Params:
///   array = Dynamic array to insert into.
///   position = Index before which `value` is inserted (`<= size(array)`).
///   value = Element moved into the inserted slot.
///
/// Returns: True on success, or false if the array could not grow.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// assert(pushBack(array, 1));
/// assert(pushBack(array, 3));
/// assert(insert(array, 1, 2));
/// assert(slice(array) == [1, 2, 3]);
/// ---
bool insert(T)(ref DynamicArray!T array, size_t position, T value) {
	assert(validateInvariants(array), "insert needs a valid array");

	immutable before = size(array);
	T* slot = insertUninitialized(array, position, 1);
	if (slot is null) {
		assert(size(array) == before, "array size is unchanged");
		fp.lifecycle.endLifetime(value);
		return false;
	}
	fp.lifecycle.moveInto(*slot, value);

	assert(validateInvariants(array), "insert leaves the array valid");
	assert(size(array) == before + 1, "array size increased by one");
	assert(slot is array.ptr + position, "the value landed at position");
	return true;
}

// wrapper: container vocabulary every reader knows
/// Inserts `value` before element 0, moving every element up one.
/// Returns false if the array could not grow, leaving it unchanged.
///
/// Params:
///   array = Dynamic array to prepend to.
///   value = Element moved into index 0.
///
/// Returns: True on success, or false if the array could not grow.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// assert(pushBack(array, 2));
/// assert(pushFront(array, 1));
/// assert(slice(array) == [1, 2]);
/// ---
bool pushFront(T)(ref DynamicArray!T array, T value) {
	return insert(array, 0, value);
}

/// Appends a copy of every element of `source`, which may view `destination` itself.
/// Returns false if the array could not grow or overflowed (leaving it unchanged), or if an element's copy was refused (ending the copied elements and restoring the previous size).
///
/// Params:
///   destination = Dynamic array to append elements onto.
///   source = Slice of elements to copy and append (may alias `destination`).
///
/// Returns: True on success, or false on overflow, refusal, or failed element copy.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// int[3] more = [1, 2, 3];
/// assert(concatenate(array, more[]));
///
/// auto copy = clone(array);
/// scope(exit) free(copy);
/// assert(concatenate(array, copy));
/// assert(size(array) == 6);
/// assert(array[5] == 3);
/// ---
bool concatenate(T)(ref DynamicArray!T destination, inout(T)[] source) @trusted {
	assert(validateInvariants(destination), "concatenate needs a valid destination");

	if (source.length == 0) return true;

	immutable preSize = size(destination);
	if (source.length > size_t.max - preSize) return false;
	immutable newSize = preSize + source.length;

	// Growing frees the old block, so a `source` viewing `destination` is found again by its offset.
	immutable ptrdiff_t selfOffset = overlaps(destination.ptr, source) ? source.ptr - destination.ptr : -1;
	if (maybeGrow(destination.ptr, newSize, GrowthPolicy.extendSize, CapacityPolicy.powerOfTwo) is null)
		return false;

	const(T)* from = selfOffset >= 0 ? destination.ptr + selfOffset : source.ptr;
	if (!fp.lifecycle.copyRange(destination.ptr + preSize, cast(T*) from, source.length)) {
		fp.lifecycle.endLifetimes(destination.ptr + preSize, source.length);
		headerOf(destination.ptr).base.size = preSize;
		return false;
	}

	assert(validateInvariants(destination), "concatenate leaves the destination valid");
	assert(size(destination) == newSize, "the array grew by exactly the source's length");
	return true;
}

// wrapper: takes a DynamicArray where the other overload takes a slice
/// Ditto
///
/// Params:
///   T = Element type.
///   destination = Dynamic array to append elements onto.
///   source = Dynamic array whose elements are copied and appended.
///
/// Returns: True on success, or false on overflow, refusal, or failed element copy.
bool concatenate(T)(ref DynamicArray!T destination, const DynamicArray!T source) {
	return concatenate(destination, slice(source));
}


// --- removal and reordering --------------------------------------------------

/// Removes the last `count` elements, one by default, keeping capacity and ending their lifetimes.
/// `count` must be no greater than the size.
/// Returns a pointer to where the first removed element was.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to pop elements from.
///   count = Number of trailing elements to remove (`<= size(array)`).
///
/// Returns: Pointer to where the first removed element resided.
///
/// Examples:
/// ---
/// auto array = create!int(5);
/// scope(exit) free(array);
/// assert(removeLast(array, 3) is array.ptr + 2);
/// assert(size(array) == 2);
/// assert(capacity(array) == 5);
/// cast(void) removeLast(array);
/// assert(size(array) == 1);
/// ---
T* removeLast(T)(ref DynamicArray!T array, size_t count = 1) @trusted {
	assert(validateInvariants(array), "removeLast needs a valid array");
	assert(count <= size(array), "index or range is within container bounds");

	Header* header = headerOf(array.ptr);
	immutable before = header.base.size;
	header.base.size = before - count;
	fp.lifecycle.endLifetimes(array.ptr + header.base.size, count);

	assert(validateInvariants(array), "removeLast leaves the array valid");
	assert(size(array) == before - count, "the array shrank by exactly count");
	return array.ptr + header.base.size;
}

/// Removes `count` elements starting at `start`, shifting later elements down and ending the removed elements' lifetimes.
/// Capacity is kept; `shrinkToFit` releases it.
/// Returns a pointer to element `start`, or one past the last element when nothing followed the removed range.
/// It cannot fail.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to remove elements from.
///   start = Index of the first element to remove.
///   count = Number of consecutive elements to remove.
///
/// Returns: Pointer to element `start` after shifting later elements down, which is one past the end when the range reached the end.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// int[5] values = [0, 1, 2, 3, 4];
/// assert(concatenate(array, values[]));
/// immutable before = capacity(array);
/// assert(*removeRange(array, 1, 2) == 3);
/// assert(slice(array) == [0, 3, 4]);
/// assert(capacity(array) == before);
/// ---
T* removeRange(T)(ref DynamicArray!T array, size_t start, size_t count) @trusted {
	assert(validateInvariants(array), "removeRange needs a valid array");
	assert(count <= size(array), "the range is no longer than the array");
	assert(start <= size(array) - count, "the range lies within the array");

	immutable oldSize = size(array);
	if (count > 0) {
		headerOf(array.ptr).base.size -= count;
		static if (fp.lifecycle.isBitMoveable!T) {
			immutable tailBytes = (oldSize - start - count) * T.sizeof;
			core.stdc.string.memmove(array.ptr + start, array.ptr + start + count, tailBytes);
		} else {
			// Ending them first: only the first removed slot is a shift destination, so the rest would otherwise be zeroed while live.
			fp.lifecycle.endLifetimes(array.ptr + start, count);
			for (size_t i = start; i < oldSize - count; ++i)
				fp.lifecycle.moveInto(array.ptr[i], array.ptr[i + count]);
		}
	}

	assert(validateInvariants(array), "removeRange leaves the array valid");
	assert(size(array) == oldSize - count, "the array shrank by exactly count");
	return array.ptr + start;
}

// wrapper: container vocabulary every reader knows
/// Removes element `position`, moving every later element down one.
/// Returns a pointer to element `position`, which now holds what followed it, or one past the end if `position` was the last element.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to remove an element from.
///   position = Index of the element to remove (`< size(array)`).
///
/// Returns: Pointer to element `position` after shifting later elements down, or one past the end.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// int[3] values = [1, 2, 3];
/// assert(concatenate(array, values[]));
/// assert(*removeAt(array, 0) == 2);
/// assert(slice(array) == [2, 3]);
/// ---
T* removeAt(T)(ref DynamicArray!T array, size_t position) {
	return removeRange(array, position, 1);
}

/// Moves element `head` out, leaving its slot zeroed, and advances `head`, for a dynarray used as a queue starting at `head`.
/// Once at least half the array has been taken, the taken slots are removed and `head` resets to 0 (amortized O(1)).
/// It cannot fail.
///
/// Params:
///   T = Element type.
///   array = Dynamic array used as a FIFO queue.
///   head = Index of the next front element; incremented and reset on compaction.
///
/// Returns: Element moved out of slot `head`.
///
/// Examples:
/// ---
/// DynamicArray!int queue;
/// scope(exit) free(queue);
/// int[3] values = [1, 2, 3];
/// assert(concatenate(queue, values[]));
/// size_t head = 0;
/// assert(takeFrontAmortized(queue, head) == 1);
/// assert(head == 1);
/// assert(queue[0] == 0);
/// assert(takeFrontAmortized(queue, head) == 2);
/// assert(head == 0);
/// assert(slice(queue) == [3]);
/// ---
T takeFrontAmortized(T)(ref DynamicArray!T array, ref size_t head) @trusted {
	assert(validateInvariants(array), "takeFrontAmortized needs a valid array");
	assert(head < size(array), "index or range is within container bounds");

	immutable remaining = size(array) - head - 1;
	T value;
	fp.lifecycle.moveInto(value, array.ptr[head]);

	// A bit-moveable move leaves the source alone; zeroing it keeps a taken element from showing through.
	static if (fp.lifecycle.isBitMoveable!T)
		core.stdc.string.memset(&array.ptr[head], 0, T.sizeof);

	++head;
	if (head * 2 >= size(array)) {
		cast(void) removeRange(array, 0, head);
		head = 0;
	}

	assert(validateInvariants(array), "takeFrontAmortized leaves the array valid");
	assert(size(array) - head == remaining, "exactly one element left the queue");
	return value;
}

/// Removes element `position` by moving the last element into its place (O(1), does not preserve order) and ends its lifetime.
/// It cannot fail.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to remove an element from.
///   position = Index of the element replaced by the last element (`< size(array)`).
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// int[4] values = [1, 2, 3, 4];
/// assert(concatenate(array, values[]));
/// swapRemove(array, 0);
/// assert(slice(array) == [4, 2, 3]);
/// ---
void swapRemove(T)(ref DynamicArray!T array, size_t position) @trusted {
	assert(validateInvariants(array), "swapRemove needs a valid array");
	assert(position < size(array), "index or range is within container bounds");

	immutable before = size(array);
	immutable last = before - 1;
	if (position != last) {
		fp.lifecycle.endLifetime(array.ptr[position]);
		fp.lifecycle.moveInto(array.ptr[position], array.ptr[last]);
	}
	cast(void) removeLast(array);

	assert(validateInvariants(array), "swapRemove leaves the array valid");
	assert(size(array) == before - 1, "the array shrank by one");
}

/// Keeps the elements for which `keep` returns true, in order, ending the others' lifetimes; capacity is kept.
/// Returns how many were removed.
/// It cannot fail.
///
/// Params:
///   keep = Unary predicate returning true for elements to preserve.
///   T = Element type.
///   array = Dynamic array filtered in place.
///
/// Returns: Number of elements removed.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// int[5] values = [1, 2, 3, 4, 5];
/// assert(array.concatenate(values[]));
/// assert(array.retain!(value => value % 2 == 1) == 2);
/// assert(array.slice == [1, 3, 5]);
/// ---
size_t retain(alias keep, T)(ref DynamicArray!T array) @trusted {
	assert(validateInvariants(array), "retain needs a valid array");

	immutable before = size(array);
	size_t kept = 0;
	foreach (i; 0 .. before) {
		if (!keep(array.ptr[i])) {
			fp.lifecycle.endLifetime(array.ptr[i]);
			continue;
		}
		if (kept != i) fp.lifecycle.moveInto(array.ptr[kept], array.ptr[i]);
		++kept;
	}
	headerOf(array.ptr).base.size = kept;

	assert(validateInvariants(array), "retain leaves the array valid");
	assert(kept <= before, "retained element count does not exceed previous size");
	assert(size(array) == kept, "array size matches retained element count");
	return before - kept;
}

/// Removes every element equal to the last one kept before it, so a sorted array holds each value once; capacity is kept.
/// `same(kept, element)` decides, `fp.lifecycle.equal` by default.
/// Returns how many were removed.
/// It cannot fail.
///
/// Params:
///   same = Binary equivalence predicate `(kept, candidate)`.
///   T = Element type.
///   array = Dynamic array deduplicated in place.
///
/// Returns: Number of duplicate elements removed.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) array.free();
/// int[6] values = [1, 1, 2, 3, 3, 3];
/// assert(array.concatenate(values[]));
/// assert(array.unique == 3);
/// assert(array.slice == [1, 2, 3]);
/// assert(array.unique!((kept, next) => next - kept < 2) == 1);
/// assert(array.slice == [1, 3]);
/// ---
size_t unique(alias same = fp.lifecycle.equal, T)(ref DynamicArray!T array) @trusted {
	assert(validateInvariants(array), "unique needs a valid array");

	immutable before = size(array);
	if (before == 0) return 0;

	size_t kept = 1;
	foreach (i; 1 .. before) {
		if (same(array.ptr[kept - 1], array.ptr[i])) {
			fp.lifecycle.endLifetime(array.ptr[i]);
			continue;
		}
		if (kept != i) fp.lifecycle.moveInto(array.ptr[kept], array.ptr[i]);
		++kept;
	}
	headerOf(array.ptr).base.size = kept;

	assert(validateInvariants(array), "unique leaves the array valid");
	assert(kept <= before, "retained element count does not exceed previous size");
	assert(size(array) == kept, "array size matches retained element count");
	return before - kept;
}

/// Sets the size to 0, keeping the capacity and ending the elements' lifetimes.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to empty while keeping capacity.
///
/// Examples:
/// ---
/// auto array = create!int(4);
/// scope(exit) free(array);
/// clear(array);
/// assert(size(array) == 0);
/// assert(capacity(array) == 4);
/// ---
void clear(T)(ref DynamicArray!T array) @trusted {
	assert(validateInvariants(array), "clear needs a valid array");

	fp.lifecycle.endLifetimes(array.ptr, size(array));
	headerOf(array.ptr).base.size = 0;

	assert(validateInvariants(array), "clear leaves the array valid");
	assert(size(array) == 0, "a cleared array is empty");
}

/// Moves the elements into a new block whose capacity equals the size, or 1 for an empty array, and frees the old one.
/// It always reallocates, even when the capacity already equals the size, so pointers into `array` are invalidated and the call can be refused; on a null `array` it allocates a one-element block.
/// Returns null if the allocator refused, in which case `array` is unchanged.
///
/// Params:
///   T = Element type.
///   array = Dynamic array to reallocate to exact capacity.
///
/// Returns: Pointer to the new block's first element, or null on refusal.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// assert(reserve(array, 50) !is null);
/// assert(pushBack(array, 1));
/// assert(shrinkToFit(array) !is null);
/// assert(capacity(array) == 1);
/// assert(array[0] == 1);
/// ---
T* shrinkToFit(T)(ref DynamicArray!T array) @trusted {
	assert(validateInvariants(array), "shrinkToFit needs a valid array");

	immutable count = size(array);
	DynamicArray!T fitted;
	if (growToSize(fitted, count) is null) return null;

	if (array.ptr !is null) {
		fp.lifecycle.moveRange(fitted.ptr, array.ptr, count);
		// `headerOf(null)` is the shared dummy, not an allocation.
		cast(void) fp.pointer.allocator(headerOf(array.ptr), 0);
	}
	array = fitted;

	assert(validateInvariants(array), "shrinkToFit leaves the array valid");
	assert(size(array) == count, "shrinking keeps every element");
	assert(capacity(array) == (count == 0 ? 1 : count), "capacity is exactly the size, or 1 when empty");
	return array.ptr;
}

/// Swaps the `count` elements starting at `firstStart` with the `count` starting at `secondStart`; both ranges must lie within the size and must not overlap.
///
/// Params:
///   T = Element type.
///   array = Dynamic array containing both ranges.
///   firstStart = Starting index of the first range.
///   secondStart = Starting index of the second non-overlapping range.
///   count = Number of elements to swap between the two ranges.
///
/// Examples:
/// ---
/// DynamicArray!int array;
/// scope(exit) free(array);
/// int[4] values = [1, 2, 3, 4];
/// assert(concatenate(array, values[]));
/// swapRange(array, 0, 2, 2);
/// assert(slice(array) == [3, 4, 1, 2]);
/// ---
void swapRange(T)(ref DynamicArray!T array, size_t firstStart, size_t secondStart, size_t count) @trusted {
	assert(validateInvariants(array), "swapRange needs a valid array");
	assert(count <= size(array), "each range is no longer than the array");
	assert(firstStart <= size(array) - count, "the first range lies within the array");
	assert(secondStart <= size(array) - count, "the second range lies within the array");
	assert(firstStart == secondStart || firstStart + count <= secondStart || secondStart + count <= firstStart, "distinct ranges must not overlap");

	if (firstStart == secondStart || count == 0) return;

	static if (fp.lifecycle.isBitMoveable!T) {
		ubyte[swapScratchBytes] scratch = void;
		ubyte* first = cast(ubyte*)(array.ptr + firstStart);
		ubyte* second = cast(ubyte*)(array.ptr + secondStart);
		immutable size_t bytes = count * T.sizeof;
		for (size_t done = 0; done < bytes; done += scratch.length) {
			immutable remaining = bytes - done;
			immutable chunk = remaining < scratch.length ? remaining : scratch.length;
			core.stdc.string.memcpy(scratch.ptr, first + done, chunk);
			core.stdc.string.memcpy(first + done, second + done, chunk);
			core.stdc.string.memcpy(second + done, scratch.ptr, chunk);
		}
	} else {
		foreach (i; 0 .. count)
			fp.lifecycle.swapInto(array.ptr[firstStart + i], array.ptr[secondStart + i]);
	}

	assert(validateInvariants(array), "swapRange leaves the array valid");
}


// --- package helpers ---------------------------------------------------------

/// A dynarray's header: its capacity in front of the `fp.pointer.Header` every fat pointer has, after the padding that aligns the elements.
package struct Header {
	ubyte[fp.pointer.headerPadding!(size_t.sizeof + fp.pointer.Header.sizeof)] padding; /// Aligns the elements after the header.
	size_t capacity; /// Elements storable without reallocating.
	fp.pointer.Header base; /// The fat pointer header, with the size.

	static assert(base.offsetof == capacity.offsetof + size_t.sizeof, "fp.pointer.valid reads the capacity just before the base header");
}

/// Whether `maybeGrow` leaves the recorded size alone or raises it to `newSize`.
package enum GrowthPolicy : ubyte {
	keepSize, /// Only the capacity grows.
	extendSize, /// The size grows to `newSize` as well.
}

/// Whether `maybeGrow` allocates exact capacity or rounds up to the next power of two.
package enum CapacityPolicy : ubyte {
	exact, /// Allocate exactly the capacity asked for.
	powerOfTwo, /// Round the capacity up to a power of two.
}

// wrapper: names the header lookup for a dynarray header
/// The header in front of dynarray pointer `pointer`, or a zeroed thread-local dummy for null.
package Header* headerOf(inout void* pointer) {
	return fp.pointer.containerHeaderOf!Header(pointer);
}

/// Whether the non-empty slice `view` starts inside the elements of fat pointer `array`, which may be null.
package bool overlaps(T)(const T* array, const(T)[] view) @trusted {
	return view.length != 0 && array !is null && view.ptr >= array && view.ptr < array + fp.pointer.size(array);
}

/// The smallest power of two not below `value`; 0 when that does not fit in a `size_t`, and 0 for 0.
package size_t upperPowerOfTwo(size_t value) pure {
	// Smears the highest set bit of `value - 1` into every lower bit; adding one then gives the power of two.
	size_t smeared = value - 1;
	for (size_t shift = 1; shift < size_t.sizeof * 8; shift <<= 1)
		smeared |= smeared >> shift;

	assert(((smeared + 1) & smeared) == 0, "the result is a power of two, or 0 on wraparound");
	assert(smeared + 1 >= value || smeared + 1 == 0 || value == 0, "the result is not below value unless it wrapped");
	return smeared + 1;
}

/// The growth engine behind every function that adds elements: makes room for `newSize` elements, reallocating only if capacity is short.
/// Returns a pointer to element `newSize - 1`, `array` when `newSize` is 0, or null on refusal or overflow, leaving `array` unchanged.
package T* maybeGrow(T)(ref T* array, size_t newSize, GrowthPolicy growth, CapacityPolicy sizing) @trusted {
	mixin fp.pointer.requireAlignable!T;
	assert(array is null || fp.pointer.valid(array), "a non-null array is a live fat pointer");
	assert(array is null || fp.pointer.headerOf(array).type == fp.pointer.PointerType.dynarray, "a non-null array is a dynarray");

	immutable extend = growth == GrowthPolicy.extendSize;
	if (array !is null) {
		Header* header = headerOf(array);
		if (header.capacity >= newSize) {
			if (extend && newSize > header.base.size) header.base.size = newSize;

			assert(header.base.size <= header.capacity, "the size stays within capacity");
			return newSize == 0 ? array : array + (newSize - 1);
		}
	}

	immutable newCapacity = computeNewCapacity!T(array is null, newSize, sizing);
	if (newCapacity < newSize) return null;
	if (newCapacity > size_t.max / T.sizeof) return null;

	immutable oldSize = array is null ? 0 : headerOf(array).base.size;
	T* newData = reallocateStorage!T(array, newCapacity * T.sizeof, newCapacity, oldSize);
	if (newData is null) return null;

	Header* newHeader = headerOf(newData);
	newHeader.capacity = newCapacity;
	newHeader.base.size = extend ? newSize : oldSize;
	array = newData;

	assert(newHeader.capacity >= newSize, "the new block has room for newSize elements");
	assert(newHeader.base.size <= newHeader.capacity, "the size stays within capacity");
	return newSize == 0 ? array : array + (newSize - 1);
}


// --- helpers -----------------------------------------------------------------

private enum size_t defaultSizeBytes = 16;

// The swap buffer `swapRange` exchanges bit-moveable elements through, a chunk at a time.
private enum size_t swapScratchBytes = 1024;

private size_t computeNewCapacity(T)(bool wasNull, size_t newSize, CapacityPolicy sizing) pure {
	// Even a null array gets a capacity of at least one, so `create!T(0)` is a real allocation.
	size_t newCapacity = sizing == CapacityPolicy.exact ? newSize : upperPowerOfTwo(newSize);
	if (wasNull && sizing == CapacityPolicy.powerOfTwo && newCapacity < defaultSizeBytes / T.sizeof)
		newCapacity = defaultSizeBytes / T.sizeof;
	if (newCapacity == 0) newCapacity = 1;
	return newCapacity;
}

// A block of `bytes` element bytes holding `array`'s `oldSize` elements, freeing `array`; or null on refusal or overflow, leaving `array` as it was.
private T* reallocateStorage(T)(T* array, size_t bytes, size_t newCapacity, size_t oldSize) @trusted {
	static if (fp.lifecycle.isBitMoveable!T) {
		if (array is null) return cast(T*) fp.pointer.allocateContainer!Header(bytes, fp.pointer.PointerType.dynarray);

		// The header and the terminator byte come on top of the elements.
		if (bytes > size_t.max - Header.sizeof - 1) return null;
		ubyte* raw = cast(ubyte*) fp.pointer.allocator(headerOf(array), Header.sizeof + bytes + 1);
		if (raw is null) return null;

		assert(cast(size_t) raw % fp.pointer.maxAlignment == 0, "allocation is properly aligned");
		T* newData = cast(T*)(raw + Header.sizeof);
		(cast(ubyte*) newData)[bytes] = 0;
		return newData;
	} else {
		T* newData = cast(T*) fp.pointer.allocateContainer!Header(bytes, fp.pointer.PointerType.dynarray);
		if (newData is null) return null;

		fp.lifecycle.emptySlots(newData, newCapacity);
		if (array !is null) {
			fp.lifecycle.moveRange(newData, array, oldSize);
			cast(void) fp.pointer.allocator(headerOf(array), 0);
		}
		return newData;
	}
}

// Narrows `array` to its `count` elements from `start`, ending the others and moving those down; it allocates nothing, so it cannot fail.
private void keepOnly(T)(ref DynamicArray!T array, size_t start, size_t count) @trusted {
	assert(start <= size(array), "the kept range starts within the array");
	assert(count <= size(array) - start, "the kept range lies within the array");

	immutable before = size(array);
	fp.lifecycle.endLifetimes(array.ptr + start + count, before - start - count);
	if (start > 0) {
		fp.lifecycle.endLifetimes(array.ptr, start < count ? start : count);
		static if (fp.lifecycle.isBitMoveable!T) {
			core.stdc.string.memmove(array.ptr, array.ptr + start, count * T.sizeof);
		} else {
			// Ascending, each destination was either ended above or already moved from.
			foreach (i; 0 .. count)
				fp.lifecycle.moveInto(array.ptr[i], array.ptr[start + i]);
			if (start > count) fp.lifecycle.endLifetimes(array.ptr + count, start - count);
		}
	}
	headerOf(array.ptr).base.size = count;

	assert(validateInvariants(array), "keepOnly leaves the array valid");
	assert(size(array) == count, "the array holds exactly the kept range");
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	static import fp.string;
	static import fp.testing;

	private __gshared fp.pointer.Allocator poisonUnderlying;

	private void* poisoningAllocator(void* pointer, size_t size) @trusted {
		// The prefix holds the size and keeps the memory aligned.
		enum prefix = fp.pointer.maxAlignment;
		if (size == 0) {
			if (pointer !is null) {
				size_t* block = cast(size_t*)(cast(ubyte*) pointer - prefix);
				core.stdc.string.memset(pointer, 0xAA, *block);
				cast(void) poisonUnderlying(block, 0);
			}
			return null;
		}
		size_t* fresh = cast(size_t*) poisonUnderlying(null, size + prefix);
		if (fresh is null) return null;
		*fresh = size;
		ubyte* out_ = cast(ubyte*) fresh + prefix;
		if (pointer !is null) {
			size_t* block = cast(size_t*)(cast(ubyte*) pointer - prefix);
			immutable oldSize = *block;
			core.stdc.string.memcpy(out_, pointer, oldSize < size ? oldSize : size);
			core.stdc.string.memset(pointer, 0xAA, oldSize);
			cast(void) poisonUnderlying(block, 0);
		}
		return out_;
	}

	/// Overwrites each block as it is freed so stale-pointer reads see garbage; restore with `endPoisoningAllocator`.
	package fp.pointer.Allocator beginPoisoningAllocator() {
		poisonUnderlying = fp.pointer.allocator;
		fp.pointer.allocator = &poisoningAllocator;
		return poisonUnderlying;
	}

	/// Ditto
	package void endPoisoningAllocator(fp.pointer.Allocator previous) {
		fp.pointer.allocator = previous;
	}

	private __gshared fp.pointer.Allocator dirtyUnderlying;

	private void* dirtyAllocator(void* pointer, size_t size) {
		void* block = dirtyUnderlying(pointer, size);
		if (pointer is null && block !is null) core.stdc.string.memset(block, 0x55, size);
		return block;
	}

	/// Fills every newly allocated block with `0x55` bytes to catch uninitialized slot reads; restore with `endDirtyAllocator`.
	package fp.pointer.Allocator beginDirtyAllocator() {
		dirtyUnderlying = fp.pointer.allocator;
		fp.pointer.allocator = &dirtyAllocator;
		return dirtyUnderlying;
	}

	/// Ditto
	package void endDirtyAllocator(fp.pointer.Allocator previous) {
		fp.pointer.allocator = previous;
	}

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

		void copyTo(ref Handle destination) @nogc nothrow { destination.data = data; }
	}
}

@system unittest {
	DynamicArray!int neverAllocated;
	assert(!valid(neverAllocated), "a null handle is not a live dynarray");
	assert(validateInvariants(neverAllocated), "a null handle is a well-formed array");
	assert(capacity(neverAllocated) == 0, "a null handle has no capacity");
	assert(size(neverAllocated) == 0, "a null handle has no elements");
}

@system unittest {
	DynamicArray!int array;
	scope(exit) assert(array.isNull, "free nulled the handle");
	scope(exit) free(array);

	assert(reserve(array, 20) !is null, "reserving a small capacity succeeds");
	assert(capacity(array) == 20, "reserve allocates exactly the capacity asked for");
	assert(size(array) == 0, "reserve leaves the size alone");

	// A zero size has no last element to point at, so the array pointer itself is returned rather than one slot before its start.
	assert(reserve(array, 0) is array.ptr, "reserving 0 returns the array pointer");
	assert(growToSize(array, 0) is array.ptr, "growing to 0 returns the array pointer");
	assert(grow(array, 0) is array.ptr, "growing by 0 returns the array pointer");
	assert(maybeGrow(array.ptr, 0, GrowthPolicy.extendSize, CapacityPolicy.powerOfTwo) is array.ptr, "growth to 0 returns the array pointer");
	assert(size(array) == 0, "growth to 0 adds no elements");

	// Nothing appended means nothing allocated: a null array stays null rather than getting a first page.
	DynamicArray!int untouched;
	assert(grow(untouched, 0) is null, "growing a null array by 0 returns its null pointer");
	assert(untouched.isNull, "growing a null array by 0 allocates nothing");

	// Reserving or growing a null array to 0 does allocate a one-element block.
	DynamicArray!int reservedEmpty;
	scope(exit) free(reservedEmpty);
	assert(reserve(reservedEmpty, 0) !is null, "reserving 0 on a null array allocates");
	assert(capacity(reservedEmpty) == 1, "the allocation has room for one element");

	auto zeroed = create!int(0);
	assert(!zeroed.isNull, "creating an empty array allocates");
	scope(exit) free(zeroed);
	assert(size(zeroed) == 0, "an array created empty has no elements");
	assert(capacity(zeroed) == 1, "an array created empty has room for one element");

	assert(pushBack(array, 5), "pushing within capacity succeeds");
	assert(pushFront(array, 6), "pushing within capacity succeeds");
	assert(pushBack(array, 7), "pushing within capacity succeeds");
	assert(capacity(array) == 20, "pushing within capacity does not reallocate");
	assert(slice(array) == [6, 5, 7], "pushFront went first and pushBack last");
	assert(array[0] == 6, "indexing reads the first element");
	assert(*back(array) == 7, "back points at the last element");

	int[2] extra = [8, 9];
	assert(concatenate(array, extra[]), "concatenating within capacity succeeds");
	assert(slice(array) == [6, 5, 7, 8, 9], "concatenate appended in order");

	assert(*removeAt(array, 1) == 7, "removeAt returns the element that followed");
	assert(*removeLast(array) == 9, "removeLast points at where the last element was");
	assert(removeAt(array, 2) is array.ptr + 2, "removing the last element returns one past the end");
	assert(pushBack(array, 8), "pushing within capacity succeeds");
	swapRange(array, 0, 1, 1);
	assert(capacity(array) == 20, "removal and swapping keep the capacity");
	assert(slice(array) == [7, 6, 8], "the swap exchanged the first two elements");

	// 300 ints span two scratch chunks, the second one partial.
	DynamicArray!int wide;
	scope(exit) free(wide);
	foreach (i; 0 .. 601)
		assert(pushBack(wide, i), "pushing a small array succeeds");
	swapRange(wide, 1, 301, 300);
	assert(wide[0] == 0, "an element before both ranges stays");
	assert(wide[1] == 301, "the first range took the second's first element");
	assert(wide[300] == 600, "the first range took the second's last element");
	assert(wide[301] == 1, "the second range took the first's first element");
	assert(wide[600] == 300, "the second range took the first's last element");

	DynamicArray!int copy;
	scope(exit) free(copy);
	assert(cloneTo(copy, array), "cloning a small array succeeds");
	assert(copy.ptr !is array.ptr, "a clone has its own allocation");
	assert(capacity(copy) == 20, "keepCapacity reserves the source's spare capacity");
	assert(slice(copy) == [7, 6, 8], "a clone holds the source's elements");

	// Cloning into itself keeps the elements it had and its capacity.
	assert(cloneTo(array, array), "cloning an array into itself succeeds");
	assert(slice(array) == [7, 6, 8], "cloning into itself keeps the elements");
	assert(capacity(array) == 20, "cloning into itself keeps the capacity");

	auto cloned = clone(array);
	scope(exit) free(cloned);
	assert(!cloned.isNull, "cloning a small array succeeds");
	assert(cloned.ptr !is array.ptr, "a clone has its own allocation");
	assert(slice(cloned) == [7, 6, 8], "a clone holds the source's elements");

	assert(shrinkToFit(array) !is null, "shrinking a small array succeeds");
	assert(capacity(array) == 3, "shrinking makes the capacity the size");
	assert(slice(array) == [7, 6, 8], "shrinking keeps the elements");

	// A tight array is reallocated all the same.
	const int* tight = array.ptr;
	assert(shrinkToFit(array) !is null, "shrinking a tight array succeeds");
	assert(array.ptr !is tight, "shrinking always moves to a new block");

	// Removing a middle range keeps the elements on both sides, and shrinking afterwards keeps them too.
	assert(pushBack(array, 0), "pushing a small array succeeds");
	assert(pushBack(array, 1), "pushing a small array succeeds");
	assert(removeRange(array, 1, 2) !is null, "removing a range returns its start");
	assert(shrinkToFit(array) !is null, "shrinking a small array succeeds");
	assert(capacity(array) == 3, "shrinking makes the capacity the size");
	assert(slice(array) == [7, 0, 1], "elements on both sides of the range survive");

	DynamicArray!int none;
	assert(shrinkToFit(none) !is null, "shrinking a null array allocates");
	assert(size(none) == 0, "a shrunk null array is empty");
	assert(capacity(none) == 1, "a shrunk null array has room for one element");
	free(none);

	clear(array);
	assert(size(array) == 0, "a cleared array is empty");
	assert(capacity(array) == 3, "clearing keeps the capacity");

	// An emptied array keeps a capacity, which is what makes it `fp.pointer.valid` with no elements.
	auto emptied = create!int(3);
	assert(!emptied.isNull, "creating a small array succeeds");
	scope(exit) free(emptied);
	assert(cloneTo(emptied, array, ShrinkPolicy.shrinkToFit), "cloning an empty array succeeds");
	assert(fp.pointer.valid(emptied.ptr), "an emptied array is still a live fat pointer");
	assert(size(emptied) == 0, "cloning an empty array empties the destination");
	assert(capacity(emptied) == 3, "shrinkToFit does not reduce a destination's capacity");
	assert(shrinkToFit(array) !is null, "shrinking an empty array succeeds");
	assert(fp.pointer.valid(array.ptr), "a shrunk empty array is still a live fat pointer");
	assert(size(array) == 0, "a shrunk empty array is empty");
	assert(capacity(array) == 1, "a shrunk empty array keeps room for one element");

	// Only `source`'s two elements are copied: reading more would overrun `source` and overwrite `destination`'s spare slots.
	auto destination = create!int(8);
	assert(!destination.isNull, "creating a small array succeeds");
	scope(exit) free(destination);
	assert(size(destination) == 8, "create makes exactly the elements asked for");
	assert(capacity(destination) == 8, "create allocates no spare capacity");
	slice(destination)[] = -1;
	DynamicArray!int source;
	assert(pushBack(source, 1), "pushing a small array succeeds");
	assert(pushBack(source, 2), "pushing a small array succeeds");
	assert(cloneTo(destination, source, ShrinkPolicy.shrinkToFit), "cloning a small array succeeds");
	assert(slice(destination) == [1, 2], "the destination holds exactly the source's elements");
	foreach (i; 2 .. 8)
		assert(destination.ptr[i] == -1, "slots past the source's size are not written");

	free(cast(const DynamicArray!int) source);

	// Cloning from a slice copies its exact elements.
	int* heap = fp.pointer.allocate!int(10);
	assert(heap !is null, "a small allocation succeeds");
	scope(exit) fp.pointer.free(heap);
	heap[0 .. 10] = 4;
	DynamicArray!int fromHeap;
	scope(exit) free(fromHeap);
	assert(cloneTo(fromHeap, fp.pointer.slice(heap)), "cloning a small slice succeeds");
	assert(size(fromHeap) == 10, "a slice clone holds every element");
	assert(capacity(fromHeap) == 10, "a slice clone has no spare capacity");
	assert(fromHeap[9] == 4, "a slice clone copies the elements");

	// Checking a dynarray handle against a heap pointer reads only the shared 16-byte header.
	auto foreign = DynamicArray!int(heap);
	assert(!valid(foreign), "a heap pointer is not a dynarray");
	assert(!validateInvariants(foreign), "a heap pointer fails the dynarray invariants");
	assert(capacity(foreign) == 0, "a heap pointer has no dynarray capacity");

	// Appending an array to itself must read it from where growing moved it, not the freed block.
	auto previous = beginPoisoningAllocator();
	scope(exit) endPoisoningAllocator(previous);
	auto doubled = create!int(4);
	assert(!doubled.isNull, "creating a small array succeeds");
	scope(exit) free(doubled);
	foreach (i; 0 .. 4)
		doubled[i] = i;
	assert(concatenate(doubled, doubled), "appending an array to itself succeeds");
	assert(concatenate(doubled, doubled[1 .. 3]), "appending part of an array to itself succeeds");
	assert(slice(doubled) == [0, 1, 2, 3, 0, 1, 2, 3, 1, 2], "self-appends read the moved elements");

	static struct Wide { align(fp.pointer.maxAlignment) ubyte byte_; }
	DynamicArray!Wide wides;
	scope(exit) free(wides);
	foreach (i; 0 .. 20)
		assert(pushBack(wides, Wide(cast(ubyte) i)), "pushing a small array succeeds");
	assert(cast(size_t) wides.ptr % Wide.alignof == 0, "elements are aligned to maxAlignment");
	assert(wides[19].byte_ == 19, "over-aligned elements keep their values across growth");
}

@system unittest {
	// Every growth path, under an allocator that refuses.
	auto previous = fp.testing.limitAllocations();
	DynamicArray!int fresh;
	assert(growToSize(fresh, 4) is null, "growing is refused");
	assert(fresh.isNull, "a refused growth leaves a null array null");
	assert(create!int(4).isNull, "creating is refused");
	assert(!pushBack(fresh, 1), "pushing is refused");
	fp.testing.restoreAllocator(previous);

	DynamicArray!int existing;
	assert(pushBack(existing, 11), "pushing a small array succeeds");
	assert(pushBack(existing, 22), "pushing a small array succeeds");
	scope(exit) free(existing);
	// Use up the spare capacity, so that everything below has to reallocate.
	while (size(existing) < capacity(existing))
		assert(pushBack(existing, 0), "pushing within capacity succeeds");
	immutable filled = size(existing);
	const int* before = existing.ptr;

	previous = fp.testing.limitAllocations();
	assert(reserve(existing, 4096) is null, "reserving is refused");
	assert(!pushBack(existing, 33), "pushing past capacity is refused");
	static immutable int[2] more = [44, 55];
	assert(!concatenate(existing, more[]), "concatenating past capacity is refused");
	assert(!concatenate(existing, existing), "appending a full array to itself is refused");
	assert(insertUninitialized(existing, 0, 4096) is null, "opening a gap past capacity is refused");
	assert(!insert(existing, 0, 66), "inserting past capacity is refused");
	assert(!pushFront(existing, 77), "pushing to the front past capacity is refused");
	assert(clone(existing).isNull, "cloning is refused");
	assert(cloneTo(existing, existing), "cloning an array into itself needs no allocation");
	// Swapping needs no allocation.
	swapRange(existing, 0, 1, 1);
	swapRange(existing, 0, 1, 1);
	fp.testing.restoreAllocator(previous);

	// Growing a null array past its default capacity takes one allocation, not a default-sized one that a refused second leaves behind.
	previous = fp.testing.limitAllocations(1);
	assert(grow(fresh, 100) !is null, "one allocation is enough to grow a null array far");
	fp.testing.restoreAllocator(previous);
	assert(size(fresh) == 100, "growing a null array adds the elements asked for");
	assert(capacity(fresh) == 128, "grow rounds the capacity up to a power of two");
	free(fresh);

	// Sizes whose byte counts wrap are refused before reaching the allocator; `size_t.max / 4 + 2` ints are 4 bytes past the top.
	assert(grow(existing, size_t.max) is null, "a size that wraps is refused");
	assert(insertUninitialized(existing, 0, size_t.max) is null, "a gap that wraps the size is refused");
	assert(reserve(existing, size_t.max / 4 + 2) is null, "a capacity whose byte count wraps is refused");
	assert(growToSize(fresh, size_t.max / 4 + 2) is null, "a size whose byte count wraps is refused");
	assert(fresh.isNull, "a refused growth leaves a null array null");
	DynamicArray!ubyte bytes;
	assert(reserve(bytes, size_t.max) is null, "a capacity with no room for the header is refused");
	assert(maybeGrow(bytes.ptr, (size_t.max >> 1) + 2, GrowthPolicy.extendSize, CapacityPolicy.powerOfTwo) is null, "a capacity whose power of two wraps is refused");
	assert(bytes.isNull, "a refused growth leaves a null array null");

	assert(existing.ptr is before, "refused calls leave the allocation in place");
	assert(size(existing) == filled, "refused calls leave the size alone");
	assert(existing[0] == 11, "refused calls leave the elements alone");
	assert(existing[1] == 22, "refused calls leave the elements alone");
	swapRange(existing, 0, 1, 1);
	assert(existing[0] == 22, "swapping exchanged the first two elements");
	assert(existing[1] == 11, "swapping exchanged the first two elements");
}

@system unittest {
	static int ended = 0;
	static struct Numbered {
		int id;

		void finalize() @nogc nothrow {
			if (id) ++ended;
			id = 0;
		}
	}
	DynamicArray!Numbered array;
	scope(exit) free(array);
	foreach (id; 1 .. 5)
		assert(pushBack(array, Numbered(id)), "pushing a small array succeeds");
	assert(growToSize(array, 2) !is null, "growing to a smaller size succeeds");
	assert(size(array) == 4, "growToSize never shrinks");
	assert(ended == 0, "growToSize ends nothing");
	assert(resize(array, 2) is array.ptr + 1, "resize returns its new last element");
	assert(size(array) == 2, "resize shrinks to the size asked for");
	assert(ended == 2, "resize ended the dropped elements");
	assert(array[1].id == 2, "resize keeps the elements before the cut");
	assert(resize(array, 3) is array.ptr + 2, "resize returns its new last element");
	assert(size(array) == 3, "resize grows to the size asked for");
	assert(array[2].id == 0, "resize grows with empty elements");
}

@system unittest {
	static assert(fp.lifecycle.isBitMoveable!int, "an int's lifetime is its bytes");
	static assert(!fp.lifecycle.isBitMoveable!Handle, "a handle with hooks has a lifetime");

	DynamicArray!Handle array;
	scope(exit) free(array);
	finalizeCount = 0;

	assert(pushBack(array, Handle(cast(int*) 1)), "pushing a small array succeeds");
	assert(pushBack(array, Handle(cast(int*) 2)), "pushing a small array succeeds");
	assert(size(array) == 2, "both pushes landed");
	assert(array[1].data == cast(int*) 2, "the second push is last");
	assert(finalizeCount == 0, "pushing moves without ending");

	// Growing moves the elements without ending their lifetimes.
	assert(reserve(array, 100) !is null, "reserving a small capacity succeeds");
	assert(size(array) == 2, "reserving keeps the size");
	assert(array[0].data == cast(int*) 1, "reserving keeps the elements");
	assert(finalizeCount == 0, "reallocating moves without ending");

	assert(insertUninitialized(array, 1, 1) is array.ptr + 1, "opening a gap returns its first slot");
	// The gap is left empty, so removing it without filling it finalizes nothing.
	assert(array[1].data is null, "a gap in a lifetime type is empty");
	array[1].data = cast(int*) 3;
	assert(size(array) == 3, "the gap added one element");
	assert(array[0].data == cast(int*) 1, "elements before the gap stay");
	assert(array[1].data == cast(int*) 3, "the gap holds what was written");
	assert(array[2].data == cast(int*) 2, "elements after the gap moved up");

	assert(removeRange(array, 0, 1) is array.ptr, "removing a range returns its start");
	assert(finalizeCount == 1, "the removed element was ended");
	assert(array[0].data == cast(int*) 3, "later elements moved down");
	assert(array[1].data == cast(int*) 2, "later elements moved down");

	swapRange(array, 0, 1, 1);
	assert(array[0].data == cast(int*) 2, "swapping exchanged the elements");
	assert(array[1].data == cast(int*) 3, "swapping exchanged the elements");

	// Shrinking after a removal moves the survivors into the new block without ending them again.
	assert(removeRange(array, 0, 1) is array.ptr, "removing a range returns its start");
	assert(shrinkToFit(array) !is null, "shrinking a small array succeeds");
	assert(finalizeCount == 2, "only the removed element was ended");
	assert(size(array) == 1, "shrinking keeps the size");
	assert(array[0].data == cast(int*) 3, "shrinking keeps the survivor");

	// A middle range of more than one element: only the first removed slot is a shift destination.
	assert(pushBack(array, Handle(cast(int*) 4)), "pushing a small array succeeds");
	assert(pushBack(array, Handle(cast(int*) 5)), "pushing a small array succeeds");
	assert(pushBack(array, Handle(cast(int*) 6)), "pushing a small array succeeds");
	assert(removeRange(array, 1, 2) is array.ptr + 1, "removing a range returns its start");
	assert(finalizeCount == 4, "both removed elements were ended");
	assert(size(array) == 2, "the range left the array");
	assert(array[0].data == cast(int*) 3, "elements before the range stay");
	assert(array[1].data == cast(int*) 6, "the element after the range moved down");

	DynamicArray!Handle copy;
	scope(exit) free(copy);
	assert(cloneTo(copy, array), "cloning a small array succeeds");
	assert(size(copy) == 2, "a clone holds every element");
	assert(copy[0].data == cast(int*) 3, "a clone copies the elements in order");
	assert(copy[1].data == cast(int*) 6, "a clone copies the elements in order");

	// Cloning into an array longer than the source drops the extra elements, ending their lifetimes.
	DynamicArray!Handle longer;
	scope(exit) free(longer);
	assert(pushBack(longer, Handle(cast(int*) 7)), "pushing a small array succeeds");
	assert(pushBack(longer, Handle(cast(int*) 8)), "pushing a small array succeeds");
	assert(pushBack(longer, Handle(cast(int*) 9)), "pushing a small array succeeds");
	assert(cloneTo(longer, array), "cloning a small array succeeds");
	assert(size(longer) == 2, "the destination holds exactly the source's elements");
	assert(longer[0].data == cast(int*) 3, "the destination holds the source's elements");
	assert(longer[1].data == cast(int*) 6, "the destination holds the source's elements");
	assert(finalizeCount == 7, "every overwritten or dropped element was ended");

	assert(removeLast(array, 1) is array.ptr + 1, "removeLast points at where the element was");
	assert(finalizeCount == 8, "the removed element was ended");
	assert(array[0].data == cast(int*) 3, "the elements before it stay");

	clear(array);
	assert(finalizeCount == 9, "clearing ended the remaining element");
	assert(size(array) == 0, "a cleared array is empty");

	// Every slot was already empty, so freeing ends nothing.
	free(array);
	assert(finalizeCount == 9, "freeing an empty array ends nothing");
}

@system unittest {
	// A deep copy refused partway reports false, ends the elements it did copy, and leaves the container as it was.
	static int deepEnded = 0;
	static struct Deep {
		int* data;

		bool copyTo(ref Deep destination) @nogc nothrow {
			destination.data = fp.pointer.allocate!int(1);
			return destination.data !is null;
		}

		void finalize() @nogc nothrow {
			if (data is null) return;
			fp.pointer.free(data);
			++deepEnded;
		}
	}
	DynamicArray!Deep deep;
	scope(exit) free(deep);
	assert(pushBack(deep, Deep(null)), "pushing a small array succeeds");
	assert(pushBack(deep, Deep(null)), "pushing a small array succeeds");
	DynamicArray!Deep roomy;
	scope(exit) free(roomy);
	assert(reserve(roomy, 8) !is null, "reserving a small capacity succeeds");
	assert(pushBack(roomy, Deep(null)), "pushing within capacity succeeds");
	deepEnded = 0;
	// Only the first deep copy is granted.
	const oneCopy = fp.testing.limitAllocations(1);
	assert(!concatenate(roomy, deep), "concatenating fails at the refused second copy");
	assert(size(roomy) == 1, "a failed concatenate restores the size");
	assert(roomy[0].data is null, "a failed concatenate leaves the original elements alone");
	assert(deepEnded == 1, "the element copied before the refusal was ended");
	assert(!cloneTo(roomy, deep, ShrinkPolicy.shrinkToFit), "cloning fails when every copy is refused");
	assert(size(roomy) == 0, "a refused copy leaves the destination empty");
	assert(deepEnded == 1, "nothing more was copied, so nothing more was ended");
	fp.testing.restoreAllocator(oneCopy);
	assert(concatenate(roomy, deep), "concatenating with copies granted succeeds");
	assert(size(roomy) == 2, "both elements were appended");
	assert(roomy[0].data !is null, "the appended elements were deep-copied");
	assert(cloneTo(roomy, deep), "cloning with copies granted succeeds");
	assert(size(roomy) == 2, "the destination holds the source's elements");

	// The slice form likewise: a shorter source ends the extra elements, the array's own slice copies nothing, and a refused copy leaves it empty.
	assert(cloneTo(roomy, slice(deep)[0 .. 1]), "cloning a slice succeeds");
	assert(size(roomy) == 1, "the extra element was dropped");
	const kept = roomy[0].data;
	assert(cloneTo(roomy, roomy[]), "cloning an array's own slice succeeds");
	assert(size(roomy) == 1, "an array's own slice keeps its size");
	assert(roomy[0].data is kept, "an array's own slice copies nothing");
	const noCopy = fp.testing.limitAllocations(0);
	immutable refusedSlice = !cloneTo(roomy, slice(deep));
	fp.testing.restoreAllocator(noCopy);
	assert(refusedSlice, "cloning a slice fails when its copies are refused");
	assert(size(roomy) == 0, "a refused copy leaves the destination empty");

	// A refused append ends the value's lifetime, since the call took it over.
	finalizeCount = 0;
	auto tight = create!Handle(1);
	assert(!tight.isNull, "creating a small array succeeds");
	assert(pushBack(tight, Handle(cast(int*) 5)), "pushing a small array succeeds");
	auto rationed = fp.testing.limitAllocations();
	assert(!pushBack(tight, Handle(cast(int*) 4)), "pushing past capacity is refused");
	assert(finalizeCount == 1, "the refused value was ended");
	assert(size(tight) == 2, "the refused push left the array alone");
	fp.testing.restoreAllocator(rationed);
	assert(insert(tight, 1, Handle(cast(int*) 6)), "inserting with allocation allowed succeeds");
	assert(size(tight) == 3, "the insert added one element");

	// A middle range's lifetimes end at the removal, so shrinking afterwards ends nothing more.
	assert(removeRange(tight, 1, 1) is tight.ptr + 1, "removing a range returns its start");
	assert(shrinkToFit(tight) !is null, "shrinking a small array succeeds");
	assert(finalizeCount == 2, "only the removed element was ended");
	assert(size(tight) == 2, "shrinking keeps the size");
	assert(tight[0].data is null, "the empty element stays empty");
	assert(tight[1].data == cast(int*) 5, "the survivor moved down");

	free(tight);
	assert(finalizeCount == 3, "freeing ended the remaining live element");
	assert(tight.isNull, "free nulled the handle");

	// A clone refused mid-copy frees its new array instead of leaking it.
	// The array and first string copy are granted; the second is refused.
	DynamicArray!(fp.string.String) owners;
	scope(exit) free(owners);
	assert(pushBack(owners, fp.string.clone("one").get), "pushing a small array succeeds");
	assert(pushBack(owners, fp.string.clone("two").get), "pushing a small array succeeds");
	rationed = fp.testing.limitAllocations(2);
	assert(clone(owners).isNull, "a clone whose second copy is refused fails");
	fp.testing.restoreAllocator(rationed);
}

@system unittest {
	// Cloning a view of the array itself narrows it to the view, whatever the offset, and keeps every element's lifetime intact.
	static immutable string[5] letters = ["a", "b", "c", "d", "e"];
	foreach (start; 0 .. letters.length) {
		foreach (end; start .. letters.length) {
			DynamicArray!(fp.string.String) words;
			scope(exit) free(words);
			foreach (letter; letters)
				assert(pushBack(words, fp.string.clone(letter).get), "pushing a small array succeeds");
			assert(cloneTo(words, words[start .. end]), "cloning an array's own view cannot fail");
			assert(size(words) == end - start, "the array holds exactly the view");
			foreach (i; 0 .. end - start)
				assert(fp.string.equal(words[i], letters[start + i]), "each kept element is the one the view held");
		}
	}

	DynamicArray!int numbers;
	scope(exit) free(numbers);
	foreach (i; 0 .. 6)
		assert(pushBack(numbers, i), "pushing a small array succeeds");
	assert(cloneTo(numbers, numbers[2 .. 5]), "cloning an array's own view cannot fail");
	assert(slice(numbers) == [2, 3, 4], "a bit-moveable array narrows to the view");

	// An array cannot be copied onto itself or onto another handle to the same allocation.
	static if (fp.testing.catchesAborts) {
		DynamicArray!int alias_ = numbers;
		assert(fp.testing.aborts(() { cast(void) numbers.copyTo(alias_); }), "copying onto a handle sharing the allocation is rejected");
		assert(fp.testing.aborts(() { cast(void) numbers.copyTo(numbers); }), "copying an array onto itself is rejected");
	}
}

@system unittest {
	static int ended = 0;
	static struct Grouped {
		int id;

		void finalize() @nogc nothrow {
			if (id != 0) ++ended;
			id = 0;
		}

		static bool equal(ref const Grouped first, ref const Grouped second) @nogc nothrow { return first.id / 10 == second.id / 10; }
	}
	DynamicArray!Grouped array;
	scope(exit) free(array);
	foreach (id; [11, 12, 21, 31, 32, 33, 41])
		assert(pushBack(array, Grouped(id)), "pushing a small array succeeds");

	assert(unique(array) == 3, "unique removed the three later members of their groups");
	assert(ended == 3, "the removed duplicates were ended");
	assert(size(array) == 4, "one element per group is left");
	assert(array[0].id == 11, "unique keeps the first of each group");
	assert(array[1].id == 21, "unique keeps the first of each group");
	assert(array[2].id == 31, "unique keeps the first of each group");
	assert(array[3].id == 41, "unique keeps the first of each group");

	assert(retain!(element => element.id != 21)(array) == 1, "retain removed the one rejected element");
	assert(ended == 4, "the rejected element was ended");
	assert(size(array) == 3, "retain keeps the accepted elements");
	assert(array[1].id == 31, "retain closes the gap in order");

	swapRemove(array, 0);
	assert(ended == 5, "the removed element was ended");
	assert(size(array) == 2, "swapRemove removed one element");
	assert(array[0].id == 41, "the last element moved into the gap");
	assert(array[1].id == 31, "the other element stays");
	swapRemove(array, 1);
	assert(ended == 6, "removing the last element ends it");
	assert(size(array) == 1, "swapRemove removed one element");
	assert(array[0].id == 41, "the other element stays");

	// takeFrontAmortized moves each element out without ending it, and compacting ends none of the taken slots again.
	DynamicArray!Grouped queue;
	scope(exit) free(queue);
	foreach (id; [1, 2, 3])
		assert(pushBack(queue, Grouped(id)), "pushing a small array succeeds");
	size_t head = 0;
	assert(takeFrontAmortized(queue, head).id == 1, "the queue gives up its front first");
	assert(head == 1, "the head advanced past the taken element");
	assert(ended == 6, "taking moves without ending");
	assert(takeFrontAmortized(queue, head).id == 2, "the queue gives up its elements in order");
	assert(head == 0, "taking half the queue compacts it");
	assert(size(queue) == 1, "compacting removed the taken slots");
	assert(queue[0].id == 3, "the untaken element moved to the front");
	assert(ended == 6, "compacting ends none of the taken slots");

	DynamicArray!int none;
	const rationed = fp.testing.limitAllocations(0);
	assert(concatenate(none, (int[]).init), "appending nothing needs no allocation");
	assert(none.isNull, "appending nothing to a null array allocates nothing");
	fp.testing.restoreAllocator(rationed);
}

@system unittest {
	foreach (seed; 0 .. 16) {
		auto random = fp.algorithms.createRandom(seed);
		DynamicArray!int queue;
		scope(exit) free(queue);
		size_t head = 0;
		int pushed = 0, taken = 0;
		foreach (step; 0 .. 500) {
			immutable mustPush = head == size(queue);
			if (mustPush || fp.algorithms.randomChance(random, 1, 2)) {
				assert(pushBack(queue, pushed), "pushing a small queue succeeds");
				++pushed;
			} else {
				assert(takeFrontAmortized(queue, head) == taken, "the queue gives up its elements in order");
				++taken;
			}
			assert(head <= size(queue), "the head stays within the array");
			assert(size(queue) - head == pushed - taken, "the queue holds every pushed element not yet taken");
			assert(head == 0 || head * 2 < size(queue), "at most half the array is taken slots");
		}
	}
}

@system unittest {
	enum size_t topBit = size_t(1) << (size_t.sizeof * 8 - 1);
	assert(upperPowerOfTwo(1) == 1, "1 is already a power of two");
	assert(upperPowerOfTwo(5) == 8, "5 rounds up to 8");
	assert(upperPowerOfTwo(8) == 8, "a power of two is its own result");
	assert(upperPowerOfTwo((topBit >> 1) + 1) == topBit, "rounding reaches the top bit");
	assert(upperPowerOfTwo(topBit + 1) == 0, "rounding past the top bit wraps to 0");
}
