/// Core fat-pointer allocator.
/// A fat pointer is a plain `T*` with a `Header` stored immediately before element 0 (recording allocator type and element count) and a NUL terminator byte after the last element so `char*` pointers double as valid C strings.
///
/// Examples:
/// ---
/// int* pointer = allocate!int(3);
/// pointer[0] = 1;
/// assert(size(pointer) == 3);
/// free(pointer);
/// assert(pointer is null);
/// ---
module fp.pointer;

static import core.stdc.stdlib;
static import fp.lifecycle;
public import fp.lifecycle : copy, fill;

version(DigitalMars) {
	version(FpAllowDMD) {} else
		static assert(0, "build with LDC: allocateOnStack needs alloca, which DMD cannot emit under -betterC (dlang/dmd#18276); -version=FpAllowDMD only analyses the sources");
}

// --- public types and constants ----------------------------------------------

/// Signature of the function that allocates, reallocates and frees the raw memory behind every libfp container.
/// Its semantics mirror C's `realloc`:
/// $(UL
///   $(LI `pointer is null && size > 0`: allocate new memory.)
///   $(LI `pointer !is null && size > 0`: reallocate, preserving existing data.)
///   $(LI `size == 0`: free `pointer` (if non-null) and return `null`.)
/// )
///
/// The memory it returns must be aligned to `maxAlignment`, as C's `malloc`'s is.
alias Allocator = void* function(void* pointer, size_t size) @nogc nothrow;

/// The allocator every libfp container on this thread uses.
/// Each thread has its own, except on wasm, where LDC makes thread-locals one shared global.
/// Reassign it to plug in your own, and restore the previous one when done.
///
/// Examples:
/// ---
/// static size_t calls;
/// static Allocator underlying;
/// static void* counting(void* pointer, size_t size) @nogc nothrow {
/// 	++calls;
/// 	return underlying(pointer, size);
/// }
/// underlying = allocator;
/// allocator = &counting;
/// scope(exit) allocator = underlying;
///
/// int* pointer = allocate!int(1);
/// free(pointer);
/// assert(calls == 2);
/// ---
Allocator allocator = &defaultAllocator;

/// How a fat pointer's memory was allocated, as recorded in its `Header`.
/// Every tag shares the high byte `validityTag`, so `valid` can reject memory that was never a fat pointer.
enum PointerType : ushort {
	none = 0, /// Not a fat pointer (or null).
	stack = validityTag | 0xFF, /// From `Array` or `allocateOnStack`.
	heap = validityTag | 0xFE, /// From `allocate` or `resize`.
	dynarray = validityTag | 0xFD, /// An `fp.dynarray`.
	hashTable = validityTag | 0xFC, /// An `fp.hashtable`.
}

/// The bookkeeping stored immediately before a fat pointer's first element.
/// The containers built on fat pointers extend it by nesting it at the end of a larger header of their own.
struct Header {
	PointerType type; /// How the memory was allocated.
	size_t size; /// The number of elements (not bytes).
}

/// The alignment of every heap fat pointer's first element, and so the largest `T.alignof` a libfp container accepts: `2 * size_t.sizeof`, which C's `malloc` guarantees.
///
/// Examples:
/// ---
/// int* pointer = allocate!int(1);
/// scope(exit) free(pointer);
/// assert(cast(size_t) pointer % maxAlignment == 0);
/// ---
enum size_t maxAlignment = 2 * size_t.sizeof;

/// The bytes from the start of a heap or `allocateOnStack` fat pointer's memory to its first element: the `Header`, after the padding that aligns the elements.
///
/// Examples:
/// ---
/// static assert(prefixBytes >= Header.sizeof);
/// static assert(prefixBytes % maxAlignment == 0);
/// ---
enum size_t prefixBytes = headerPadding!(Header.sizeof) + Header.sizeof;

/// Returned by libfp's index searches (`fp.string.find`, `fp.algorithms.search.find`, …) when nothing matched.
/// Searches that return a pointer or a `Nullable` report a miss as null instead.
enum size_t notFound = size_t.max;

/// Returned in place of an index by functions that return one, when an allocation they needed was refused.
/// Like `notFound`, it is never a valid index.
enum size_t allocationRefused = notFound - 1;

/// A fat pointer to `N` elements in automatic (stack) storage, with its header and terminator alongside.
/// It converts to `T*` implicitly.
/// Unlike the heap containers, it accepts any `T.alignof`.
/// Elements whose type declares a lifetime have it ended when the declaration goes out of scope, and such an `Array` must not be copied: the copy shares the elements' bytes, so both would end the same lifetimes.
///
/// Params:
///   T = Element type.
///   N = Compile-time number of elements in stack storage.
///
/// Examples:
/// ---
/// Array!(int, 4) array;
/// array[0] = 3;
/// assert(array.size == 4);
/// assert(array.pointerType == PointerType.stack);
/// ---
struct Array(T, size_t N) {
	ubyte[(T.alignof - Header.sizeof % T.alignof) % T.alignof] padding; /// Alignment padding before `header`.
	Header header = Header(PointerType.stack, N); /// Stack fat pointer header.
	T[N] storage; /// Inline element storage.
	ubyte terminator = 0; /// Trailing zero byte for C-string compatibility.

	// Automatic storage cannot outlive the declaration, so elements with a lifetime declared must have it ended here.
	static if (!fp.lifecycle.isBitMoveable!T) {
		@disable this(this);
		~this() @nogc nothrow { fp.lifecycle.endLifetimes(storage.ptr, N); }
	}

	/// The fat pointer itself.
	///
	/// Returns: Fat pointer to the inline storage.
	///
	/// Examples:
	/// ---
	/// Array!(char, 2) text;
	/// char* pointer = text.ptr;
	/// assert(size(pointer) == 2);
	/// ---
	@property inout(T)* ptr() inout pure return {
		return storage.ptr;
	}

	alias ptr this;
}


@nogc nothrow:


// --- heap allocation ---------------------------------------------------------

/// Allocates a heap fat pointer to `count` uninitialized `T`s, or returns null if `count` is 0, the allocator refused, or their byte count would overflow.
/// Elements whose lifetime is not their bytes are left empty.
///
/// Params:
///   T = Element type.
///   count = Number of elements to allocate.
///
/// Returns: Heap fat pointer to `count` elements, or null if `count == 0`, overflow, or refusal.
///
/// Examples:
/// ---
/// float* pointer = allocate!float(4);
/// scope(exit) free(pointer);
/// assert(size(pointer) == 4);
/// assert(pointerType(pointer) == PointerType.heap);
/// ---
T* allocate(T)(size_t count) {
	mixin requireAlignable!T;

	T* pointer = cast(T*) resizeHeapArray(null, T.sizeof, count);
	fp.lifecycle.emptySlots(pointer, count);

	assert(validateInvariants(pointer), "a fresh allocation is a well-formed fat pointer or null");
	assert(pointer is null || pointerType(pointer) == PointerType.heap, "allocate makes heap fat pointers");
	assert(pointer is null || size(pointer) == count, "the header records the requested element count");
	return pointer;
}

/// Resizes heap fat pointer `pointer` (or allocates one, if `pointer` is null) to `count` elements, preserving the existing ones.
/// Returns null if the allocator refused or their byte count would overflow, in which case `pointer` is still valid.
/// A `count` of 0 instead frees `pointer`, also returning null, so `pointer` must not be used or freed again.
/// Elements whose lifetime is not their bytes are ended in the slots `pointer` loses and left empty in the ones it gains; shrinking such a type moves the kept elements into a new block.
///
/// Params:
///   pointer = Existing heap fat pointer (or null to allocate fresh).
///   count = New element count (0 frees `pointer`).
///
/// Returns: Resized heap fat pointer, or null on refusal, overflow, or `count == 0`.
///
/// Examples:
/// ---
/// int* pointer = allocate!int(2);
/// pointer[1] = 7;
/// int* bigger = resize(pointer, 10);
/// assert(bigger !is null);
/// pointer = bigger;
/// scope(exit) free(pointer);
/// assert(size(pointer) == 10);
/// assert(pointer[1] == 7);
/// ---
T* resize(T)(T* pointer, size_t count) {
	mixin requireAlignable!T;
	assert(validateInvariants(pointer), "pointer must be a well-formed fat pointer or null");
	assert(pointer is null || pointerType(pointer) == PointerType.heap, "only heap fat pointers can be resized");

	immutable oldSize = size(pointer);
	static if (!fp.lifecycle.isBitMoveable!T) {
		// Moving through a fresh block keeps `moveTo` hooks working on growth and ends removed elements on shrink.
		if (count == 0) {
			fp.lifecycle.endLifetimes(pointer, oldSize);
			cast(void) resizeHeap(pointer, 0);
			return null;
		}
		if (pointer !is null && count != oldSize) {
			T* data = cast(T*) resizeHeapArray(null, T.sizeof, count);
			if (data is null) return null;

			fp.lifecycle.emptySlots(data, count);
			immutable kept = count < oldSize ? count : oldSize;
			fp.lifecycle.moveRange(data, pointer, kept);
			if (count < oldSize) fp.lifecycle.endLifetimes(pointer + count, oldSize - count);
			cast(void) resizeHeap(pointer, 0);

			assert(validateInvariants(data), "the moved-into block is a well-formed fat pointer");
			assert(size(data) == count, "the new block records the requested element count");
			return data;
		}
	}

	T* data = cast(T*) resizeHeapArray(cast(void*) pointer, T.sizeof, count);
	if (data !is null && count > oldSize) fp.lifecycle.emptySlots(data + oldSize, count - oldSize);

	assert(validateInvariants(data), "the resized block is a well-formed fat pointer or null");
	assert(data is null || size(data) == count, "a successful resize records the requested element count");
	return data;
}

/// Frees heap fat pointer `pointer`, which may be null but must not be another kind of fat pointer, ending the lifetimes of its elements first.
/// The `ref` overload also sets `pointer` to null.
///
/// Params:
///   pointer = Heap fat pointer to finalize and release (set to null).
///
/// Examples:
/// ---
/// int* pointer = allocate!int(1);
/// free(pointer);
/// assert(pointer is null);
/// free(pointer); // freeing null is a no-op
/// ---
void free(T)(ref T* pointer) {
	free(cast(const T*) pointer);
	pointer = null;
}

/// Ditto
///
/// Params:
///   pointer = Heap fat pointer to finalize and release.
void free(T)(const T* pointer) {
	assert(validateInvariants(pointer), "pointer must be a well-formed fat pointer or null");
	assert(pointer is null || pointerType(pointer) == PointerType.heap, "only heap fat pointers are freed here");

	fp.lifecycle.endLifetimes(cast(T*) pointer, size(pointer));
	cast(void) resizeHeap(cast(void*) pointer, 0);
}


// --- stack allocation --------------------------------------------------------

/// Declares `T* name`, a fat pointer to `countExpr` elements allocated on the stack with C's `alloca`, for when the size is only known at run time; prefer `Array` when it is known at compile time.
///
/// It is a mixin template because C's `alloca` must run in the stack frame that uses the memory.
/// That memory lives until the enclosing function returns, not until the end of the block, so using it in a loop or a deeply recursive function grows the stack with every pass.
/// Unlike `Array`, no destructor ends the elements' lifetimes, since the only thing in scope is a plain `T*`; call `fp.lifecycle.endLifetimes` before the frame goes away if `T` declares one.
/// It also declares `nameStackCount` and `nameStackBytes` (with `name` capitalized) alongside.
///
/// Params:
///   T         = element type
///   name      = identifier the resulting `T*` is bound to
///   countExpr = source text of a `size_t` expression for the element count
///
/// Examples:
/// ---
/// size_t count = 5;
/// mixin allocateOnStack!(float, "scratch", "count");
/// foreach (ref value; slice(scratch)) value = 1.5f;
/// assert(size(scratch) == 5);
/// assert(scratch[4] == 1.5f);
/// ---
mixin template allocateOnStack(T, string name, string countExpr) {
	// The body resolves names where it is mixed in, which need not have `fp` in scope.
	static import core.stdc.stdlib;
	static import fp.pointer;
	mixin fp.pointer.requireAlignable!T;
	mixin(
		"immutable " ~ name ~ "StackCount = cast(size_t)(" ~ countExpr ~ ");"
		~ "ubyte* " ~ name ~ "StackBytes = cast(ubyte*) core.stdc.stdlib.alloca(fp.pointer.stackAllocationBytes!T(" ~ name ~ "StackCount));"
		~ "T* " ~ name ~ " = fp.pointer.initializeStackHeader(cast(T*)(" ~ name ~ "StackBytes + fp.pointer.prefixBytes), " ~ name ~ "StackCount);"
	);
}

/// Writes a stack header and terminator around `count` elements at `data`, returning `data`.
/// `allocateOnStack` calls it as an initializer expression, since a mixin template's body cannot hold statements; it is public because that expression runs in the caller's scope.
///
/// Params:
///   data = Pointer to element storage immediately following the stack header.
///   count = Number of elements in the stack allocation.
///
/// Returns: `data` after writing its stack header and trailing zero byte.
///
/// Examples:
/// ---
/// align(maxAlignment) ubyte[prefixBytes + 3 * int.sizeof + 1] buffer;
/// int* pointer = initializeStackHeader(cast(int*)(buffer.ptr + prefixBytes), 3);
/// assert(pointer.size == 3);
/// assert(pointer.pointerType == PointerType.stack);
/// ---
T* initializeStackHeader(T)(T* data, size_t count) @trusted {
	assert(data !is null, "the stack storage must exist");
	assert(cast(size_t) data % T.alignof == 0, "the stack storage must be aligned for T");

	Header* header = headerOf(data);
	header.type = PointerType.stack;
	header.size = count;
	(cast(ubyte*) data)[T.sizeof * count] = 0;
	fp.lifecycle.emptySlots(data, count);

	assert(count == 0 || validateInvariants(data), "a non-empty stack allocation is a well-formed fat pointer");
	return data;
}

/// Computes the stack byte count for `count` elements of `T`, asserting it does not overflow `size_t`.
/// `allocateOnStack` calls it in its `alloca` argument, since a mixin template cannot hold statements.
///
/// Params:
///   T = Element type.
///   count = Number of elements to allocate on the stack.
///
/// Returns: Total bytes needed on the stack including header and terminator.
///
/// Examples:
/// ---
/// assert(stackAllocationBytes!int(4) == prefixBytes + 4 * int.sizeof + 1);
/// ---
size_t stackAllocationBytes(T)(size_t count) {
	assert(count <= (size_t.max - prefixBytes - 1) / T.sizeof, "the stack byte count must not overflow size_t");

	return prefixBytes + T.sizeof * count + 1;
}

/// Rejects, at compile time, an element type `T` whose alignment exceeds `maxAlignment`, which only `Array` can hold.
///
/// Params:
///   T = Element type whose alignment is checked against `maxAlignment`.
///
/// Examples:
/// ---
/// mixin requireAlignable!long;
/// ---
mixin template requireAlignable(T) {
	// The mixin site need not have `fp` in scope.
	static import fp.pointer;
	static assert(T.alignof <= fp.pointer.maxAlignment, T.stringof ~ " needs more alignment than maxAlignment; only fp.pointer.Array accepts it");
}


// --- queries -----------------------------------------------------------------

/// Whether `pointer` is a live fat pointer of any kind.
/// A dynarray or hash table that has capacity but no elements yet is valid; any other empty one is not.
/// It reads the `prefixBytes` before `pointer`, so `pointer` must be null or point just past readable memory; for any other pointer it reads out of bounds, and stray bytes there could be taken for a header.
///
/// Params:
///   pointer = Null, or a pointer whose `prefixBytes` predecessors are readable.
///
/// Returns: True if `pointer` points to a live fat pointer allocation.
///
/// Examples:
/// ---
/// int* pointer = allocate!int(1);
/// scope(exit) free(pointer);
/// assert(valid(pointer));
/// assert(!valid(cast(int*) null));
/// ---
pragma(inline, true)
bool valid(inout void* pointer) @trusted {
	if (pointer is null) return false;

	const(Header)* header = headerOf(pointer);
	if ((cast(ushort) header.type & validityMask) != validityTag) return false;
	if (header.size > 0) return true;

	// Only dynarray and hash table headers have a `capacity` field in front of this one; reading it for any other kind overruns the allocation.
	if (header.type != PointerType.dynarray && header.type != PointerType.hashTable) return false;
	immutable capacity = *cast(const(size_t)*)(cast(const(ubyte)*) header - size_t.sizeof);
	return capacity > 0;
}

/// Whether `pointer` satisfies every fat pointer invariant: null, or a valid fat pointer whose size is not a sentinel and whose heap pointer is aligned to `maxAlignment`.
///
/// Params:
///   pointer = Null or a fat pointer, as `valid` requires.
///
/// Returns: True if `pointer` is null or satisfies all fat pointer invariants.
///
/// Examples:
/// ---
/// int* pointer = allocate!int(2);
/// scope(exit) free(pointer);
/// assert(validateInvariants(pointer));
/// assert(validateInvariants(cast(int*) null));
/// ---
bool validateInvariants(inout void* pointer) @trusted {
	if (pointer is null) return true;
	if (!valid(pointer)) return false;

	const(Header)* header = headerOf(pointer);
	if (header.size == notFound || header.size == allocationRefused) return false;
	if (header.type != PointerType.stack && cast(size_t) pointer % maxAlignment != 0) return false;
	return true;
}

/// How `pointer` was allocated, or `PointerType.none` if it is null.
///
/// Params:
///   pointer = Fat pointer to inspect (may be null).
///
/// Returns: `PointerType` describing `pointer`'s allocation kind, or `PointerType.none` if null.
///
/// Examples:
/// ---
/// Array!(int, 1) array;
/// assert(pointerType(array) == PointerType.stack);
/// assert(pointerType(cast(int*) null) == PointerType.none);
/// ---
PointerType pointerType(inout void* pointer) {
	if (pointer is null) return PointerType.none;
	assert((cast(ushort) headerOf(pointer).type & validityMask) == validityTag, "pointer must be a fat pointer, whose header carries the validity tag");

	return headerOf(pointer).type;
}

/// The number of elements (not bytes) in fat pointer `pointer`, or 0 if it is not valid.
/// Like `valid`, it reads the bytes before `pointer`, so `pointer` must be null or a pointer `valid` may inspect.
///
/// Params:
///   pointer = Null or a fat pointer, as `valid` requires.
///
/// Returns: Element count recorded in `pointer`'s header, or 0 if not valid.
///
/// Examples:
/// ---
/// int* pointer = allocate!int(6);
/// scope(exit) free(pointer);
/// assert(size(pointer) == 6);
/// assert(size(cast(int*) null) == 0);
/// ---
pragma(inline, true)
size_t size(inout void* pointer) {
	if (!valid(pointer)) return 0;

	immutable size = headerOf(pointer).size;

	assert(size != notFound, "a recorded size is never the notFound sentinel");
	assert(size != allocationRefused, "a recorded size is never the allocationRefused sentinel");
	return size;
}

// wrapper: container vocabulary every reader knows
/// Whether fat pointer `pointer` holds no elements.
///
/// Params:
///   pointer = Fat pointer to query (may be null).
///
/// Returns: True if `pointer` is invalid or holds zero elements.
///
/// Examples:
/// ---
/// assert(empty(cast(int*) null));
/// int* pointer = allocate!int(1);
/// scope(exit) free(pointer);
/// assert(!empty(pointer));
/// ---
bool empty(inout void* pointer) {
	return size(pointer) == 0;
}

/// A pointer to the last element of `pointer` (to the first, if `pointer` is empty).
///
/// Params:
///   pointer = Fat pointer to query.
///
/// Returns: Pointer to the last element of `pointer`, or `pointer` when empty.
///
/// Examples:
/// ---
/// Array!(int, 2) array;
/// array[1] = 9;
/// assert(*back(array.ptr) == 9);
/// ---
inout(T)* back(T)(inout T* pointer) @trusted {
	assert(pointer is null || validateInvariants(pointer), "pointer must be a well-formed fat pointer or null");

	immutable count = size(pointer);
	return pointer + (count > 0 ? count - 1 : 0);
}

// wrapper: names slicing a fat pointer to its recorded size
/// A non-owning D slice over all of `pointer`'s elements.
///
/// Params:
///   pointer = Fat pointer to view.
///
/// Returns: Non-owning D slice over `pointer[0 .. size(pointer)]`.
///
/// Examples:
/// ---
/// Array!(int, 3) array;
/// foreach (i, ref value; slice(array.ptr)) value = cast(int) i;
/// assert(slice(array.ptr) == [0, 1, 2]);
/// ---
inout(T)[] slice(T)(inout T* pointer) {
	return pointer[0 .. size(pointer)];
}


// --- package helpers ---------------------------------------------------------

/// The padding that, put in front of a header of `bytes` bytes, makes it a whole number of `maxAlignment`s, so the elements just after it are aligned.
package enum size_t headerPadding(size_t bytes) = (maxAlignment - bytes % maxAlignment) % maxAlignment;

/// The `Header` in front of fat pointer `pointer`; `pointer` must not be null.
pragma(inline, true)
package inout(Header)* headerOf(inout void* pointer) @trusted {
	assert(pointer !is null, "pointer must not be null");
	assert(cast(size_t) pointer > Header.sizeof, "a fat pointer has room for its header below it");

	return cast(inout(Header)*)(cast(const(ubyte)*) pointer - Header.sizeof);
}

/// The container header of type `H` in front of fat pointer `pointer`, for containers that extend `Header`.
/// For null it returns a zeroed thread-local dummy so every query on a null container reads as empty rather than faulting.
package H* containerHeaderOf(H)(inout void* pointer) @trusted {
	if (pointer is null) {
		H* dummy = nullHeaderOf!H();
		*dummy = H.init;
		return dummy;
	}

	assert((cast(ushort) headerOf(pointer).type & validityMask) == validityTag, "pointer must be a fat pointer, whose header carries the validity tag");
	assert(H.sizeof >= Header.sizeof + size_t.sizeof, "a container header holds a capacity before the fat pointer header");

	return cast(H*)(cast(const(ubyte)*) pointer - H.sizeof);
}

/// Allocates `payloadBytes` bytes of elements behind a container header of type `H`, which ends in a `Header`.
/// Returns the first element, or null if the allocator refused or the total would overflow.
package void* allocateContainer(H)(size_t payloadBytes, PointerType type) @trusted {
	static assert(H.sizeof % maxAlignment == 0, H.stringof ~ " must be padded to a multiple of maxAlignment");
	assert(type == PointerType.dynarray || type == PointerType.hashTable, "only dynarrays and hash tables have container headers");

	// The header and the terminator byte come on top of the payload.
	if (payloadBytes > size_t.max - H.sizeof - 1) return null;
	ubyte* raw = cast(ubyte*) allocator(null, H.sizeof + payloadBytes + 1);
	if (raw is null) return null;

	assert(cast(size_t) raw % maxAlignment == 0, "allocation is properly aligned");

	*cast(H*) raw = H.init;
	ubyte* data = raw + H.sizeof;
	headerOf(data).type = type;
	data[payloadBytes] = 0;
	return data;
}

/// Allocates, reallocates (when `pointer` is non-null) or, when `bytes` is 0, frees a heap fat pointer of `bytes` bytes.
/// Returns null if the allocator refused or the total with the header would overflow, leaving `pointer` untouched.
package void* resizeHeap(void* pointer, size_t bytes) @trusted {
	if (pointer is null && bytes == 0) return null;
	assert(pointer is null || headerOf(pointer).type == PointerType.heap, "only heap fat pointers are reallocated or freed here");

	if (bytes == 0) {
		cast(void) allocator(cast(ubyte*) pointer - prefixBytes, 0);
		return null;
	}

	// The prefix and the terminator byte come on top of the payload.
	if (bytes > size_t.max - prefixBytes - 1) return null;
	void* base = pointer is null ? null : cast(ubyte*) pointer - prefixBytes;
	ubyte* raw = cast(ubyte*) allocator(base, prefixBytes + bytes + 1);
	if (raw is null) return null;

	assert(cast(size_t) raw % maxAlignment == 0, "allocation is properly aligned");

	ubyte* data = raw + prefixBytes;
	Header* header = headerOf(data);
	header.type = PointerType.heap;
	header.size = bytes;
	data[bytes] = 0;

	assert(validateInvariants(data), "the resized block is a well-formed fat pointer");
	assert(size(data) == bytes, "the header records the requested byte count");
	return data;
}

/// `resizeHeap` for `count` elements of `elementSize` bytes each, recording the element count rather than the byte count.
/// Returns null if the allocator refused or the byte count would overflow, leaving `pointer` untouched.
package void* resizeHeapArray(void* pointer, size_t elementSize, size_t count) @trusted {
	assert(elementSize > 0, "elements must take up bytes");

	if (count > size_t.max / elementSize) return null;
	void* data = resizeHeap(pointer, elementSize * count);
	if (data is null) return null;

	headerOf(data).size = count;

	assert(count == 0 || validateInvariants(data), "a non-empty block is a well-formed fat pointer");
	return data;
}


// --- helpers -----------------------------------------------------------------

version (Windows) version (D_BetterC) {
	static import fp.algorithms.hash;
	static import ldc.attributes;

	// MSVC's linker resolves references even from template code nothing calls, and a `Nullable`'s `toHash` hashes slices through this, which druntime defines.
	private @(ldc.attributes.weak) pragma(mangle, "_D4core8internal4hash19_bytesHashUnalignedFNaNbNiNeMAxhmZm")
	size_t bytesHashUnaligned(scope const(ubyte)[] bytes, size_t seed) pure @trusted @nogc nothrow {
		foreach (byte_; bytes)
			seed = cast(size_t) ((seed ^ byte_) * fp.algorithms.hash.fnvPrime);
		return seed;
	}
}

private enum ushort validityMask = 0xFF00;
private enum ushort validityTag = 0xFE00;

private void* defaultAllocator(void* pointer, size_t size) {
	if (size == 0) {
		if (pointer !is null) core.stdc.stdlib.free(pointer);
		return null;
	}
	return core.stdc.stdlib.realloc(pointer, size);
}

// Thread-local, since every thread querying a null container writes it.
version(WASI) {
	private template decimal(size_t value) {
		static if (value < 10) enum decimal = "0123456789"[value .. value + 1];
		else enum decimal = decimal!(value / 10) ~ decimal!(value % 10);
	}

	// LDC compiles D thread-locals as shared globals on wasm, so the dummy is declared as a real LLVM thread_local instead.
	private H* nullHeaderOf(H)() @trusted {
		static import ldc.llvmasm;
		enum name = `@"fp.pointer.nullHeader.` ~ H.mangleof ~ `"`;
		return ldc.llvmasm.__irEx!(
			name ~ " = linkonce_odr thread_local global [" ~ decimal!(H.sizeof) ~ " x i8] zeroinitializer, align " ~ decimal!(H.alignof),
			"ret ptr " ~ name, "", H*)();
	}
} else {
	private template nullHeader(H) {
		H nullHeader;
	}

	// wrapper: the portable twin of the wasm version above
	private H* nullHeaderOf(H)() @trusted {
		return &nullHeader!H;
	}
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	private __gshared int finalizeCount = 0;

	private struct Handle {
		int* data;

		void finalize() @nogc nothrow {
			if (data is null) return;
			++finalizeCount;
			data = null;
		}
	}
}

@system unittest {
	Array!(int, 20) fixed;
	fixed[10] = 6;
	assert(valid(fixed), "a stack array is a live fat pointer");
	assert(validateInvariants(fixed), "a stack array is a well-formed fat pointer");
	assert(pointerType(fixed) == PointerType.stack, "Array records the stack type");
	assert(size(fixed) == 20, "Array records its compile-time length");
	assert(fixed[10] == 6, "Array indexes its inline storage");

	// A stack array ends the lifetimes of elements whose type declares one, at the end of the block they live in.
	finalizeCount = 0;
	{
		Array!(Handle, 3) handles;
		handles[0].data = cast(int*) 1;
		assert(handles[1].data is null, "an Array of lifetime types starts empty");
	}
	assert(finalizeCount == 1, "leaving the block ended the one live element");
}

@system unittest {
	int* array = allocate!int(20);
	assert(array !is null, "a small allocation succeeds");
	scope(exit) assert(array is null, "free nulled the handle");
	scope(exit) free(array);

	array = resize!int(array, 25);
	assert(array !is null, "growing a small allocation succeeds");
	array[20] = 6;

	assert(valid(array), "a heap allocation is a live fat pointer");
	assert(validateInvariants(array), "a heap allocation is a well-formed fat pointer");
	assert(validateInvariants(cast(int*) null), "null is a well-formed fat pointer");
	assert(pointerType(array) == PointerType.heap, "allocate records the heap type");
	assert(pointerType(cast(int*) null) == PointerType.none, "null has no pointer type");
	assert(size(array) == 25, "resize records the new element count");
	assert(array[20] == 6, "a grown slot keeps what was written to it");
	assert(!empty(array), "a 25-element allocation is not empty");

	// Each thread queries null containers through a dummy header of its own, which no other thread writes.
	version(Posix) {
		static import core.sys.posix.pthread;
		static extern(C) void* dummyOf(void*) @nogc nothrow { return containerHeaderOf!Header(null); }
		core.sys.posix.pthread.pthread_t thread;
		void* theirs;
		assert(core.sys.posix.pthread.pthread_create(&thread, null, &dummyOf, null) == 0, "the helper thread starts");
		assert(core.sys.posix.pthread.pthread_join(thread, &theirs) == 0, "the helper thread joins");
		assert(theirs !is null, "the helper thread got a dummy header");
		assert(theirs !is containerHeaderOf!Header(null), "each thread has its own dummy header");
	}

	int[] view = slice(array);
	assert(view.length == 25, "slice covers every element");
	assert(view[20] == 6, "slice reads the elements in place");
	int[] tail = view[20 .. 23];
	assert(tail[0] == 6, "a sub-slice starts where asked");
	tail[1] = 8;
	assert(array[21] == 8, "writes through a slice reach the allocation");

	// A `const(int)*` lvalue would still bind to `ref T*`, with `T` deduced as `const(int)`, so only an rvalue reaches the by-value overload.
	int* other = allocate!int(4);
	assert(other !is null, "a small allocation succeeds");
	free(cast(const int*) other);

	// Byte counts that wrap must be refused, not allocated small: `size_t.max / 4 + 2` ints are 4 bytes past the top.
	assert(allocate!int(size_t.max / 4 + 2) is null, "a byte count that wraps is refused");
	assert(allocate!ubyte(size_t.max) is null, "a byte count with no room for the header is refused");
	assert(resize(array, size_t.max / 4 + 2) is null, "a resize whose byte count wraps is refused");
	assert(size(array) == 25, "a refused resize leaves the size alone");
	assert(array[20] == 6, "a refused resize leaves the elements alone");

	// Elements with a lifetime: `allocate` starts them empty, `resize` ends the slots it drops and empties the ones it adds, `free` ends the rest.
	static assert(!fp.lifecycle.isBitMoveable!Handle, "a type with finalize has a lifetime beyond its bytes");
	Handle* owned = allocate!Handle(3);
	assert(owned !is null, "a small allocation succeeds");
	assert(owned[2].data is null, "allocate starts lifetime types empty");
	owned[0].data = cast(int*) 1;
	owned[1].data = cast(int*) 2;
	finalizeCount = 0;
	Handle* shrunk = resize!Handle(owned, 1);
	assert(shrunk !is null, "shrinking succeeds");
	assert(size(shrunk) == 1, "shrinking records the smaller size");
	assert(finalizeCount == 1, "shrinking ended the one dropped live element");
	Handle* grown = resize!Handle(shrunk, 3);
	assert(grown !is null, "growing succeeds");
	assert(grown[2].data is null, "growing adds empty slots");
	assert(finalizeCount == 1, "growing ends nothing");
	free(grown);
	assert(grown is null, "free nulls the handle");
	assert(finalizeCount == 2, "free ended the remaining live element");

	// A count of 0 frees, ending every element's lifetime.
	Handle* cleared = allocate!Handle(2);
	cleared[0].data = cast(int*) 7;
	finalizeCount = 0;
	assert(resize!Handle(cleared, 0) is null, "resizing to 0 frees and returns null");
	assert(finalizeCount == 1, "resizing to 0 ended the live element");
}

@system unittest {
	// Where `fp` names something else, as after `import fp.pointer : allocateOnStack;`, the mixin must still reach its own module.
	const int fp = 0;
	mixin allocateOnStack!(int, "dynamic", "20");
	dynamic[10] = 6;
	assert(valid(dynamic), "a stack allocation is a live fat pointer");
	assert(validateInvariants(dynamic), "a stack allocation is a well-formed fat pointer");
	assert(pointerType(dynamic) == PointerType.stack, "allocateOnStack records the stack type");
	assert(size(dynamic) == 20, "allocateOnStack records the run-time count");
	assert(dynamic[10] == 6, "a stack allocation indexes its storage");
	assert(fp == 0, "the local `fp` was left alone");
	assert(dynamicStackCount == 20, "the mixin's count variable holds the evaluated count");

	// A struct, and a type the mixin site names only through a qualified import, which its `.stringof` would lose.
	static struct Pair { int first, second; }
	mixin allocateOnStack!(Pair, "pairs", "2");
	pairs[1] = Pair(3, 4);
	assert(size(pairs) == 2, "a struct stack allocation records its count");
	assert(pairs[1].second == 4, "a struct stack allocation stores its elements");
	static import core.stdc.stdio;
	mixin allocateOnStack!(core.stdc.stdio.fpos_t, "positions", "3");
	assert(size(positions) == 3, "a qualified element type is allocated");
	assert(pointerType(positions) == PointerType.stack, "a qualified element type gets a stack header");

	// Elements as aligned as `maxAlignment` allows, wherever they live; `Array` takes any alignment.
	static struct Wide { align(maxAlignment) ubyte byte_; }
	static struct Wider { align(4 * maxAlignment) ubyte byte_; }
	Wide* heap = allocate!Wide(3);
	assert(heap !is null, "a small allocation succeeds");
	scope(exit) free(heap);
	heap = resize(heap, 300);
	assert(heap !is null, "growing a small allocation succeeds");
	mixin allocateOnStack!(Wide, "wides", "3");
	const Array!(Wide, 3) wideArray;
	Array!(Wider, 3) widerArray;
	assert(cast(size_t) heap % Wide.alignof == 0, "heap elements are aligned to maxAlignment");
	assert(cast(size_t) wides % Wide.alignof == 0, "stack elements are aligned to maxAlignment");
	assert(cast(size_t) wideArray.ptr % Wide.alignof == 0, "Array elements are aligned to maxAlignment");
	assert(cast(size_t) widerArray.ptr % Wider.alignof == 0, "Array elements take alignment beyond maxAlignment");
	assert(size(heap) == 300, "a heap resize records its count");
	assert(size(wides) == 3, "a stack allocation records its count");
	assert(size(widerArray) == 3, "an over-aligned Array records its count");
	static assert(!__traits(compiles, allocate!Wider(1)), "heap allocation rejects over-aligned types");
}

@system unittest {
	// `resize` and `free` take only heap fat pointers: a stack one would be handed to the allocator.
	static import fp.testing;
	static if (fp.testing.catchesAborts) {
		Array!(int, 2) onStack;
		assert(fp.testing.aborts(() { cast(void) resize(onStack.ptr, 4); }), "resizing a stack fat pointer is rejected");
		assert(fp.testing.aborts(() { free(cast(const int*) onStack.ptr); }), "freeing a stack fat pointer is rejected");
	}
}
