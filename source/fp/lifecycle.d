/// Element lifecycle conventions for libfp containers: copying, moving, and destroying elements under `-betterC` / `@nogc`.
///
/// Every allocated container slot is either live or empty.
/// An empty value has every part that carries a lifetime all zero bytes; a type whose lifetime is its bytes (`isBitMoveable`) has none, so any bytes count as empty.
/// Containers dispatch element operations through optional hooks the element type declares itself (not through `alias this`):
/// $(UL
///   $(LI `finalize()` releases resources held by the element; it must be safe on an empty value and leave it empty.)
///   $(LI `moveTo(ref T destination)` transfers ownership into an empty `destination` and leaves the source empty (defaults to byte copy + zeroing the source).)
///   $(LI `copyTo(ref T destination)` deep-copies into an empty `destination`, optionally returning `bool` to report allocation failure (defaults to plain assignment).)
/// )
/// Structs and static arrays automatically inherit lifecycle behavior from their fields, so a struct containing a `DynamicArray!T`, `String`, `HashTable!T`, `Rope`, or `Owned!T` needs no manual hooks.
/// A union cannot know which member is live, so one with a member that carries a lifetime must declare `finalize` and `copyTo` itself.
/// Plain-data types (`isBitMoveable!T`) skip hooks completely and stay simple `memcpy` operations; D's `~this` is also honored when no `finalize` is defined.
///
/// Raw pointers (`T*`) are treated as non-owning addresses; wrap owned `fp.pointer` allocations in `Owned!T` if a container should free them automatically.
/// All lifecycle hooks, destructors, and postblits must be `@nogc nothrow`.
///
/// Examples:
/// ---
/// struct Handle { int* data; void finalize() @nogc nothrow { data = null; } }
/// Handle* slot = fp.pointer.allocate!Handle(2);
/// scope(exit) fp.pointer.free(slot);
/// slot[0].data = cast(int*) 1;
/// fp.lifecycle.moveInto(slot[1], slot[0]);
/// assert(slot[0].data is null);
/// assert(slot[1].data == cast(int*) 1);
/// fp.lifecycle.endLifetime(slot[1]);
/// ---
module fp.lifecycle;

static import core.stdc.string;
static import fp.algorithms;
static import fp.dynarray;
static import fp.hashtable;
static import fp.pointer;


@nogc nothrow:


// --- public types and traits -------------------------------------------------

/// Whether `T`'s lifetime is exactly its bytes, so every operation on it is a `memcpy`: it declares no `finalize`, `moveTo`, `copyTo`, postblit or destructor, and no field of an instance has one.
/// Static fields belong to no instance, so they do not count; nor do hooks reached only through `alias this`.
///
/// Params:
///   T = Type to test for trivial byte-copyable lifetime.
///
/// Examples:
/// ---
/// static assert(isBitMoveable!long);
/// static assert(isBitMoveable!(char[8]));
/// struct Handle { int* data; void finalize() @nogc nothrow { data = null; } }
/// static assert(!isBitMoveable!Handle);
/// ---
template isBitMoveable(T) {
	static if (is(T == struct) || is(T == union)) {
		enum isBitMoveable = !declaresHook!T && fieldsBitMoveable!T;
	} else static if (is(T == U[N], U, size_t N)) {
		enum isBitMoveable = isBitMoveable!U;
	} else {
		enum isBitMoveable = true;
	}
}

/// A hook that ends one element's lifetime from its bytes, for a container holding elements without knowing their type.
alias Finalizer = void function(inout ubyte[]);

/// An owning handle to a raw fat-pointer allocation (`fp.pointer`, or a raw container pointer), for when a container should release its `T*` elements as it is freed or shrunk.
/// Typed containers (`DynamicArray!T`, `String`, `HashTable!T`, `Rope`) already declare these hooks directly and need no `Owned` wrapper.
///
/// Params:
///   T = Element type of the owned fat pointer.
///
/// Examples:
/// ---
/// int* raw = fp.pointer.allocate!int(2);
/// fp.dynarray.DynamicArray!(Owned!int) list;
/// assert(fp.dynarray.pushBack(list, Owned!int(raw)));
/// fp.dynarray.free(list); // frees `raw` with the array
/// ---
struct Owned(T) {
	T* pointer; /// The raw fat pointer this owns, or null.

	alias pointer this;

	/// `fp.lifecycle` hooks: `finalize`, `moveTo`, and `copyTo`.
	/// `copyTo` frees what `destination` held first; it returns false if a copy was refused, or if `pointer` is a stack fat pointer, which `Owned` does not own and cannot copy, leaving `destination` null.
	/// `destination` must not be this handle or share its allocation.
	///
	/// Examples:
	/// ---
	/// static import fp.pointer;
	/// auto source = Owned!int(fp.pointer.allocate!int(1));
	/// Owned!int destination;
	/// source.moveTo(destination);
	/// assert(source.pointer is null);
	/// assert(destination.pointer !is null);
	/// destination.finalize();
	/// assert(destination.pointer is null);
	/// ---
	void finalize() @nogc nothrow {
		assert(validateInvariants(this), "an owned pointer is a well-formed fat pointer or null");

		freeOwned(pointer);
		pointer = null;
	}

	/// Ditto
	///
	/// Params:
	///   destination = Destination handle.
	void moveTo(ref Owned!T destination) @nogc nothrow {
		assert(validateInvariants(this), "an owned pointer is a well-formed fat pointer or null");
		assert(destination.pointer is null || destination.pointer !is pointer, "cannot move owned pointer onto itself");

		destination.pointer = pointer;
		pointer = null;
	}

	/// Ditto
	///
	/// Params:
	///   destination = Destination handle.
	///
	/// Returns: True on success, or false on refusal or for a stack pointer, leaving `destination` null.
	bool copyTo(ref Owned!T destination) @nogc nothrow {
		assert(validateInvariants(this), "an owned pointer is a well-formed fat pointer or null");
		assert(destination.pointer is null || destination.pointer !is pointer, "cannot copy owned pointer onto a handle to the same allocation");

		endLifetime(destination);
		if (pointer is null) return true;

		destination.pointer = cloneOwned(pointer);

		assert(destination.pointer !is pointer, "a copy never shares the original's allocation");
		assert(validateInvariants(destination), "the copy is a well-formed fat pointer or null");
		assert(destination.pointer is null || ownedCount(destination.pointer) == ownedCount(pointer), "a copy holds as many elements as the original");
		return destination.pointer !is null;
	}

	/// Whether `first` and `second` own the same elements, compared through `fp.lifecycle.equal`.
	/// A null handle owns nothing, so it equals an empty container.
	///
	/// Params:
	///   first = First owning handle to compare.
	///   second = Second owning handle to compare.
	///
	/// Returns: True if `first` and `second` own equal elements.
	///
	/// Examples:
	/// ---
	/// auto first = Owned!int(fp.pointer.allocate!int(1)), second = Owned!int(fp.pointer.allocate!int(1));
	/// scope(exit) first.finalize();
	/// scope(exit) second.finalize();
	/// first[0] = 5;
	/// second[0] = 5;
	/// assert(Owned!int.equal(first, second));
	/// ---
	static bool equal(ref const Owned first, ref const Owned second) @nogc nothrow @trusted {
		if (first.pointer is second.pointer) return true;

		immutable hashed = fp.pointer.pointerType(cast(const(void)*) first.pointer) == fp.pointer.PointerType.hashTable;
		immutable otherHashed = fp.pointer.pointerType(cast(const(void)*) second.pointer) == fp.pointer.PointerType.hashTable;
		if (hashed != otherHashed) return ownedCount(first.pointer) == 0 && ownedCount(second.pointer) == 0;
		if (ownedCount(first.pointer) != ownedCount(second.pointer)) return false;

		if (!hashed) {
			const(T)[] ours = ownedElements(first.pointer);
			const(T)[] theirs = ownedElements(second.pointer);
			foreach (i; 0 .. ours.length)
				if (!.equal(ours[i], theirs[i])) return false;
			return true;
		}
		foreach (ours; fp.hashtable.occupied(fp.hashtable.HashTable!T(cast(T*) first.pointer))) {
			bool found = false;
			foreach (theirs; fp.hashtable.occupied(fp.hashtable.HashTable!T(cast(T*) second.pointer))) {
				if (.equal(*ours, *theirs)) {
					found = true;
					break;
				}
			}
			if (!found) return false;
		}
		return true;
	}

	/// The hash of the elements `owned` owns, consistent with `equal`.
	///
	/// Params:
	///   owned = Owning handle to hash.
	///
	/// Returns: Content hash of the elements `owned` owns.
	///
	/// Examples:
	/// ---
	/// auto first = Owned!int(fp.pointer.allocate!int(1)), second = Owned!int(fp.pointer.allocate!int(1));
	/// scope(exit) first.finalize();
	/// scope(exit) second.finalize();
	/// first[0] = 5;
	/// second[0] = 5;
	/// assert(Owned!int.contentHash(first) == Owned!int.contentHash(second));
	/// ---
	static size_t contentHash(ref const Owned owned) @nogc nothrow @trusted {
		if (fp.pointer.pointerType(cast(const(void)*) owned.pointer) == fp.pointer.PointerType.hashTable) {
			size_t sum = cast(size_t) fp.algorithms.chainStart;
			foreach (element; fp.hashtable.occupied(fp.hashtable.HashTable!T(cast(T*) owned.pointer)))
				sum += .contentHash(*element);
			return sum;
		}
		ulong hash = fp.algorithms.chainStart;
		foreach (ref element; ownedElements(owned.pointer))
			hash = fp.algorithms.combine(hash, .contentHash(element));
		return cast(size_t) hash;
	}
}

// wrapper: checks the wrapped fat pointer's invariants
/// Whether `owned` is null or holds a valid fat pointer.
///
/// Params:
///   T = Element type of `owned`.
///   owned = Owning handle to validate.
///
/// Returns: True if `owned.pointer` is null or satisfies `fp.pointer.validateInvariants`.
///
/// Examples:
/// ---
/// assert(validateInvariants(Owned!int.init));
/// auto owned = Owned!int(fp.pointer.allocate!int(1));
/// scope(exit) owned.finalize();
/// assert(validateInvariants(owned));
/// ---
bool validateInvariants(T)(const Owned!T owned) @trusted {
	return fp.pointer.validateInvariants(owned.pointer);
}


// --- single-element lifetime operations --------------------------------------

/// Makes `count` slots at `slots` fit to hold elements: does nothing when their lifetime is their bytes, zeroes them otherwise, so a spare slot is always empty.
///
/// Params:
///   slots = Pointer to the start of the slot range.
///   count = Number of slots to prepare.
///
/// Examples:
/// ---
/// struct Handle { int* data; void finalize() @nogc nothrow { data = null; } }
/// Handle[2] slots;
/// emptySlots(slots.ptr, 2);
/// endLifetime(slots[0]);
/// assert(slots[0].data is null);
/// ---
void emptySlots(T)(T* slots, size_t count) @trusted {
	assert(slots is null || count <= size_t.max / T.sizeof, "the slots' byte count must not overflow size_t");

	static if (!isBitMoveable!T) {
		if (slots is null || count == 0) return;
		core.stdc.string.memset(slots, 0, T.sizeof * count);
	}
}

// bounded: the nesting of `T`'s fields and elements, at compile time
/// Ends `element`'s lifetime, leaving it empty: `finalize()` if `T` has one, else its `~this` (after which it is zeroed), else, for a struct or static array, each field's or element's lifetime in turn.
/// A bit-moveable `element` has no lifetime, so it is left as it is.
/// Safe on an already empty `element`.
///
/// Params:
///   element = Value whose lifetime ends.
///
/// Examples:
/// ---
/// struct Handle { int* data; void finalize() @nogc nothrow { data = null; } }
/// Handle handle;
/// handle.data = cast(int*) 1;
/// endLifetime(handle);
/// assert(handle.data is null);
/// endLifetime(handle);
/// ---
void endLifetime(T)(ref T element) @trusted {
	static assert(!is(T == union) || isBitMoveable!T || hasFinalize!T, "a union cannot tell which member is live, so " ~ T.stringof ~ " must declare finalize");

	static if (hasFinalize!T) {
		element.finalize();
	} else static if (composed!T) {
		static if (is(T == struct)) {
			static foreach (i; 0 .. T.tupleof.length)
				endLifetime(element.tupleof[i]);
		} else {
			foreach (ref part; element)
				endLifetime(part);
		}
	} else static if (hasDestructor!T) {
		__traits(getMember, element, "__xdtor")();
		core.stdc.string.memset(&element, 0, T.sizeof);
	}
}

// bounded: the nesting of `T`'s fields and elements, at compile time
/// Moves `source` into `destination`, ending whatever `destination` held and leaving `source` empty (a bit-moveable `source` keeps its bytes).
///
/// Params:
///   destination = Slot receiving `source`'s value (its prior lifetime is ended).
///   source = Slot moved from (left empty afterwards).
///
/// Examples:
/// ---
/// struct Handle { int* data; void finalize() @nogc nothrow { data = null; } }
/// Handle from, to;
/// from.data = cast(int*) 1;
/// moveInto(to, from);
/// assert(to.data == cast(int*) 1);
/// assert(from.data is null);
/// ---
void moveInto(T)(ref T destination, ref T source) @trusted {
	assert(&destination !is &source, "source and destination must not alias");

	static if (isBitMoveable!T) {
		core.stdc.string.memcpy(&destination, &source, T.sizeof);
	} else static if (hasMoveTo!T) {
		endLifetime(destination);
		source.moveTo(destination);
	} else static if (composed!T && hasAnyMoveTo!T) {
		static if (is(T == struct)) {
			static foreach (i; 0 .. T.tupleof.length)
				moveInto(destination.tupleof[i], source.tupleof[i]);
		} else {
			foreach (i; 0 .. T.length)
				moveInto(destination[i], source[i]);
		}
	} else {
		endLifetime(destination);
		core.stdc.string.memcpy(&destination, &source, T.sizeof);
		core.stdc.string.memset(&source, 0, T.sizeof);
	}
}

// bounded: the nesting of `T`'s fields and elements, at compile time
/// Copies `source` into `destination`, ending whatever `destination` held.
/// Uses `copyTo` if `T` has one, else a postblit through assignment, else, for a struct or static array with parts that copy themselves, each part in turn.
/// Returns false if a copy failed, leaving `destination` empty: an allocation was refused, or a `copyTo` hook reported failure for a reason of its own (`Owned` cannot copy a stack pointer).
///
/// Params:
///   destination = Slot receiving the copy (its prior lifetime is ended).
///   source = Value to copy from.
///
/// Returns: True on success, or false if a deep copy failed leaving `destination` empty.
///
/// Examples:
/// ---
/// struct Handle { int* data; bool copyTo(ref Handle destination) @nogc nothrow { destination.data = data; return true; } }
/// Handle from, to;
/// from.data = cast(int*) 1;
/// assert(copyInto(to, from));
/// assert(to.data == from.data);
/// ---
bool copyInto(T)(ref T destination, ref T source) @trusted {
	static assert(!is(T == union) || isBitMoveable!T || hasCopyTo!T, "a union cannot tell which member is live, so " ~ T.stringof ~ " must declare copyTo");
	assert(&destination !is &source, "source and destination must not alias");

	static if (isBitMoveable!T) {
		core.stdc.string.memcpy(&destination, &source, T.sizeof);
		return true;
	} else static if (hasCopyTo!T) {
		endLifetime(destination);
		static if (is(typeof(source.copyTo(destination)) == bool)) {
			return source.copyTo(destination);
		} else {
			source.copyTo(destination);
			return true;
		}
	} else static if (copiesByParts!T) {
		return copyParts(destination, source);
	} else {
		// Assignment runs a postblit, which cannot see `destination`'s old bytes, so the lifetime ends first.
		endLifetime(destination);
		destination = source;
		return true;
	}
}

// bounded: the nesting of `T`'s fields and elements, at compile time
/// Ends the lifetime of `copy`, a bit copy of another element that the caller does not store.
/// When `T` has a postblit, the copy owns its resources and releases them here; otherwise it aliases the original and is only zeroed.
///
/// Params:
///   copy = Bit-copied value to finalize or zero.
///
/// Examples:
/// ---
/// struct Handle { int* data; ~this() @nogc nothrow { data = null; } }
/// Handle original;
/// original.data = cast(int*) 1;
/// Handle copy = original;
/// discardBitCopy(copy);
/// assert(copy.data is null);
/// assert(original.data == cast(int*) 1);
/// ---
void discardBitCopy(T)(ref T copy) {
	static if (!isBitMoveable!T) {
		static if (hasPostblit!T) {
			endLifetime(copy);
		} else static if (copiesByParts!T) {
			static if (is(T == struct)) {
				static foreach (i; 0 .. T.tupleof.length)
					discardBitCopy(copy.tupleof[i]);
			} else {
				foreach (ref element; copy)
					discardBitCopy(element);
			}
		} else {
			// It shares the original's resources, so it is emptied rather than ended.
			emptySlots(&copy, 1);
		}
	}
}

// bounded: the nesting of `T`'s fields and elements, at compile time
/// Ends the lifetime of `copy`, a value made by `copyInto` that the caller does not store.
/// It owns what it holds when `T` deep-copies with `copyTo` or a postblit; otherwise it aliases the original and is only zeroed.
///
/// Params:
///   copy = Value produced by `copyInto` to finalize or zero.
///
/// Examples:
/// ---
/// struct Handle {
/// 	int* data;
/// 	void copyTo(ref Handle destination) @nogc nothrow { destination.data = data; }
/// 	void finalize() @nogc nothrow { data = null; }
/// }
/// Handle original, copy;
/// original.data = cast(int*) 1;
/// copyInto(copy, original);
/// discardCopy(copy);
/// assert(copy.data is null);
/// assert(original.data == cast(int*) 1);
/// ---
void discardCopy(T)(ref T copy) {
	static if (!isBitMoveable!T) {
		static if (hasCopyTo!T || hasPostblit!T) {
			endLifetime(copy);
		} else static if (copiesByParts!T) {
			static if (is(T == struct)) {
				static foreach (i; 0 .. T.tupleof.length)
					discardCopy(copy.tupleof[i]);
			} else {
				foreach (ref element; copy)
					discardCopy(element);
			}
		} else {
			emptySlots(&copy, 1);
		}
	}
}

/// Exchanges the two elements' lifetimes.
///
/// Params:
///   first = First value to swap.
///   second = Second value to swap.
///
/// Examples:
/// ---
/// struct Handle { int* data; void finalize() @nogc nothrow { data = null; } }
/// Handle first, second;
/// first.data = cast(int*) 1;
/// second.data = cast(int*) 2;
/// swapInto(first, second);
/// assert(first.data == cast(int*) 2);
/// assert(second.data == cast(int*) 1);
/// ---
void swapInto(T)(ref T first, ref T second) @trusted {
	if (&first is &second) return;

	static if (hasMoveTo!T || (composed!T && hasAnyMoveTo!T)) {
		T scratch;
		moveInto(scratch, first);
		moveInto(first, second);
		moveInto(second, scratch);
	} else {
		ubyte[T.sizeof] scratch;
		core.stdc.string.memcpy(scratch.ptr, &first, T.sizeof);
		core.stdc.string.memcpy(&first, &second, T.sizeof);
		core.stdc.string.memcpy(&second, scratch.ptr, T.sizeof);
	}
}


// --- raw slice copy and fill -------------------------------------------------

/// Copies the elements of `source` over `destination`, which must be the same size; the two may overlap.
/// The copy is of bytes, so it suits elements whose lifetime is their bytes (`fp.lifecycle.isBitMoveable`); it stands in for slice assignment, which needs druntime under `-betterC`.
/// It cannot fail.
///
/// Params:
///   destination = Destination slice overwritten with `source`'s bytes.
///   source = Source slice of the same length (may overlap `destination`).
///
/// Examples:
/// ---
/// char[8] buffer;
/// copy(buffer[0 .. 3], "abc");
/// assert(buffer[0 .. 3] == "abc");
/// int[4] numbers = [1, 2, 3, 4];
/// copy(numbers[1 .. 4], numbers[0 .. 3]);
/// assert(numbers == [1, 1, 2, 3]);
/// ---
void copy(T)(T[] destination, const(T)[] source) @trusted {
	static assert(isBitMoveable!T, "fp.lifecycle.copy copies bytes; move " ~ T.stringof ~ " with fp.lifecycle.moveRange or copyRange");
	assert(destination.length == source.length, "the destination must be as long as the source");
	assert(source.length == 0 || destination.ptr !is null, "a non-empty destination must exist");
	assert(source.length == 0 || source.ptr !is null, "a non-empty source must exist");

	if (source.length == 0) return;
	core.stdc.string.memmove(destination.ptr, source.ptr, T.sizeof * source.length);
}

/// Sets every element of `destination` to `value`, as C's `memset` does for bytes; like `copy`, it suits elements whose lifetime is their bytes and stands in for slice assignment under `-betterC`.
/// View raw memory as `(cast(ubyte*) memory)[0 .. bytes]` to clear it.
/// It cannot fail.
///
/// Params:
///   destination = Slice whose elements are set to `value`.
///   value = Value written into every slot of `destination`.
///
/// Examples:
/// ---
/// ubyte[4] bytes = [1, 2, 3, 4];
/// fill(bytes[1 .. 3], 0);
/// assert(bytes == [1, 0, 0, 4]);
/// long[3] numbers;
/// fill(numbers[], -1);
/// assert(numbers == [-1, -1, -1]);
/// ---
void fill(T)(T[] destination, const T value) @trusted {
	static assert(isBitMoveable!T, "fp.lifecycle.fill copies bytes; set " ~ T.stringof ~ " elements with fp.lifecycle.copyRange");
	assert(destination.ptr !is null || destination.length == 0, "a non-empty destination must exist");

	if (destination.length == 0) return;

	static if (T.sizeof == 1) {
		core.stdc.string.memset(destination.ptr, *cast(const(ubyte)*) &value, destination.length);
	} else {
		foreach (ref element; destination)
			element = value;
	}
}


// --- range lifetime operations -----------------------------------------------

/// Ends the lifetimes of the `count` elements at `slots`, leaving them empty (all zero bytes).
/// Does nothing when their lifetime is their bytes.
///
/// Params:
///   slots = Pointer to the first element to finalize.
///   count = Number of consecutive elements to finalize.
///
/// Examples:
/// ---
/// struct Handle { int* data; void finalize() @nogc nothrow { data = null; } }
/// Handle[2] slots;
/// slots[0].data = cast(int*) 1;
/// endLifetimes(slots.ptr, 2);
/// assert(slots[0].data is null);
/// ---
void endLifetimes(T)(T* slots, size_t count) @trusted {
	assert(slots !is null || count == 0, "a non-empty range must exist");
	assert(count <= size_t.max / T.sizeof, "the range's byte count must not overflow size_t");

	static if (!isBitMoveable!T) {
		if (slots is null || count == 0) return;
		foreach (i; 0 .. count)
			endLifetime(slots[i]);
		core.stdc.string.memset(slots, 0, T.sizeof * count);
	}
}

/// Moves `count` elements from `source` to `destination`, ending the lifetimes `destination` held and leaving the source slots empty (bit-moveable ones keep their bytes).
/// The ranges must not overlap.
///
/// Params:
///   destination = Start of destination slots (prior lifetimes are ended).
///   source = Start of non-overlapping source slots (left empty afterwards).
///   count = Number of elements to move.
///
/// Examples:
/// ---
/// struct Handle { int* data; void finalize() @nogc nothrow { data = null; } }
/// Handle[2] source, destination;
/// source[0].data = cast(int*) 1;
/// moveRange(destination.ptr, source.ptr, 1);
/// assert(destination[0].data == cast(int*) 1);
/// assert(source[0].data is null);
/// ---
void moveRange(T)(T* destination, T* source, size_t count) @trusted {
	assert(count == 0 || destination !is null, "non-empty destination pointer must not be null");
	assert(count == 0 || source !is null, "non-empty source pointer must not be null");
	assert(count == 0 || destination + count <= source || source + count <= destination, "source and destination ranges must not overlap");

	if (count == 0) return;
	static if (isBitMoveable!T) {
		core.stdc.string.memcpy(destination, source, T.sizeof * count);
	} else {
		foreach (i; 0 .. count)
			moveInto(destination[i], source[i]);
	}
}

/// Copies `count` elements from `source` into `destination`, ending the lifetimes `destination` held.
/// The ranges must not overlap.
/// Returns false at the first element whose copy failed, leaving the ones copied so far copied, that element empty, and the ones after it as they were.
///
/// Params:
///   destination = Start of destination slots (prior lifetimes are ended).
///   source = Start of non-overlapping source slots to copy from.
///   count = Number of elements to copy.
///
/// Returns: True if every element copied, or false at the first copy that failed.
///
/// Examples:
/// ---
/// struct Handle { int* data; bool copyTo(ref Handle destination) @nogc nothrow { destination.data = data; return true; } }
/// Handle[2] source, destination;
/// source[0].data = cast(int*) 1;
/// assert(copyRange(destination.ptr, source.ptr, 1));
/// assert(destination[0].data == cast(int*) 1);
/// ---
bool copyRange(T)(T* destination, T* source, size_t count) @trusted {
	assert(count == 0 || destination !is null, "non-empty destination pointer must not be null");
	assert(count == 0 || source !is null, "non-empty source pointer must not be null");
	assert(count == 0 || destination + count <= source || source + count <= destination, "source and destination ranges must not overlap");

	if (count == 0) return true;
	static if (isBitMoveable!T) {
		core.stdc.string.memcpy(destination, source, T.sizeof * count);
		return true;
	} else {
		foreach (i; 0 .. count)
			if (!copyInto(destination[i], source[i])) return false;
		return true;
	}
}

/// The `Finalizer` for `T`: null when its lifetime is its bytes, otherwise one that ends it with its `finalize` or `~this`.
///
/// Params:
///   T = Element type to inspect.
///
/// Returns: Function pointer finalizing a `T`, or null if `T` is bit-moveable.
///
/// Examples:
/// ---
/// struct Handle { int* data; void finalize() @nogc nothrow { data = null; } }
/// static assert(fp.lifecycle.finalizerOf!int() is null);
/// Handle[2] slots;
/// slots[0].data = cast(int*) 1;
/// fp.lifecycle.finalizerOf!Handle()(cast(inout(ubyte)[]) slots[0 .. 1]);
/// assert(slots[0].data is null);
/// ---
Finalizer finalizerOf(T)() {
	static if (isBitMoveable!T) return null;
	else return &finalizeSlot!T;
}


// --- equality and hashing ----------------------------------------------------

// bounded: the nesting of `T`'s fields and elements, at compile time
/// Zeroes the bytes of `value` that belong to no field, at any depth, so two values with the same fields have the same bytes however their padding was left.
/// It cannot fail.
///
/// Params:
///   value = Value whose padding bytes are zeroed in place.
///
/// Examples:
/// ---
/// struct Padded { ubyte small; ulong large; }
/// Padded padded;
/// (cast(ubyte*) &padded)[1] = 7;
/// normalizePadding(padded);
/// assert((cast(ubyte*) &padded)[1] == 0);
/// ---
void normalizePadding(T)(ref T value) @trusted {
	static if (is(T == struct)) {
		ubyte* raw = cast(ubyte*) &value;
		ubyte[T.sizeof] field;
		static foreach (i; 0 .. T.tupleof.length)
			field[T.tupleof[i].offsetof .. T.tupleof[i].offsetof + typeof(T.tupleof[i]).sizeof] = 1;
		for (size_t i = 0; i < T.sizeof; ++i)
			if (!field[i]) raw[i] = 0;
		static foreach (i; 0 .. T.tupleof.length) {{
			alias Member = typeof(T.tupleof[i]);
			static if (is(Member == struct)) {
				normalizePadding(value.tupleof[i]);
			} else static if (__traits(isStaticArray, Member)) {
				foreach (ref element; value.tupleof[i])
					normalizePadding(element);
			}
		}}
	} else static if (__traits(isStaticArray, T)) {
		foreach (ref element; value)
			normalizePadding(element);
	}
}

// bounded: the nesting of `T`'s fields and elements, at compile time
/// Whether `first` and `second` hold the same value: through `T.equal(first, second)` if `T` declares it, part by part for composed types, otherwise by field bytes with padding ignored.
/// A type that owns memory itself must declare `equal`.
/// It cannot fail.
///
/// Params:
///   first = First value to compare.
///   second = Second value to compare.
///
/// Returns: True if `first` and `second` are structurally equal.
///
/// Examples:
/// ---
/// struct Padded { ubyte small; ulong large; }
/// Padded first = Padded(1, 2), second = Padded(1, 2);
/// (cast(ubyte*) &first)[1] = 7;
/// assert(equal(first, second));
/// assert(!equal(first, Padded(1, 3)));
/// ---
bool equal(T)(auto ref const T first, auto ref const T second) @trusted {
	static if (declares!(T, "equal")) {
		return T.equal(first, second);
	} else static if (composed!T) {
		static if (is(T == struct)) {
			static foreach (i; 0 .. T.tupleof.length)
				if (!equal(first.tupleof[i], second.tupleof[i])) return false;
		} else {
			foreach (i; 0 .. T.length)
				if (!equal(first[i], second[i])) return false;
		}
		return true;
	} else {
		static assert(isBitMoveable!T, T.stringof ~ " owns memory, so compare it with an `equal` of its own");
		static if (!hasPadding!T) {
			return (cast(const(ubyte)*) &first)[0 .. T.sizeof] == (cast(const(ubyte)*) &second)[0 .. T.sizeof];
		} else {
			const ours = fieldBytes(first);
			const theirs = fieldBytes(second);
			return ours.bytes == theirs.bytes;
		}
	}
}

// bounded: the nesting of `T`'s fields and elements, at compile time
/// The hash of `value`, consistent with `equal`: `T.contentHash(value)` if `T` declares it, chained part by part for composed types, otherwise `fp.algorithms.hashBytes` over field bytes with padding ignored.
/// A type that owns memory itself must declare `contentHash`.
/// It cannot fail.
///
/// Params:
///   value = Value to hash.
///
/// Returns: Hash consistent with `equal`.
///
/// Examples:
/// ---
/// struct Padded { ubyte small; ulong large; }
/// Padded first = Padded(1, 2), second = Padded(1, 2);
/// (cast(ubyte*) &first)[1] = 7;
/// assert(contentHash(first) == contentHash(second));
/// ---
size_t contentHash(T)(auto ref const T value) @trusted {
	static if (declares!(T, "contentHash")) {
		return T.contentHash(value);
	} else static if (composed!T) {
		ulong hash = fp.algorithms.chainStart;
		static if (is(T == struct)) {
			static foreach (i; 0 .. T.tupleof.length)
				hash = fp.algorithms.combine(hash, contentHash(value.tupleof[i]));
		} else {
			foreach (ref element; value)
				hash = fp.algorithms.combine(hash, contentHash(element));
		}
		return cast(size_t) hash;
	} else {
		static assert(isBitMoveable!T, T.stringof ~ " owns memory, so hash it with a `contentHash` of its own");
		static if (!hasPadding!T) {
			return cast(size_t) fp.algorithms.hashBytes((cast(const(ubyte)*) &value)[0 .. T.sizeof]);
		} else {
			const fields = fieldBytes(value);
			return cast(size_t) fp.algorithms.hashBytes(fields.bytes[]);
		}
	}
}


// --- helpers -----------------------------------------------------------------

// Only `T`'s own members count: `__traits(hasMember)` would also find a member reached through `alias this` or a pointer.
private template declares(T, string hook) {
	static if (is(T == struct) || is(T == union)) {
		enum bool declares = () {
			bool found = false;
			static foreach (name; __traits(derivedMembers, T))
				if (name == hook) found = true;
			return found;
		}();
	} else {
		enum bool declares = false;
	}
}

private template hasFinalize(T) { enum hasFinalize = declares!(T, "finalize"); }
private template hasMoveTo(T) { enum hasMoveTo = declares!(T, "moveTo"); }
private template hasCopyTo(T) { enum hasCopyTo = declares!(T, "copyTo"); }

// `~this` and `this(this)` have no callable names; the compiler stores them under these.
private template hasDestructor(T) { enum hasDestructor = declares!(T, "__xdtor"); }
private template hasPostblit(T) { enum hasPostblit = declares!(T, "__xpostblit"); }
private template hasOwnPostblit(T) { enum hasOwnPostblit = declares!(T, "__postblit"); }
private template hasOwnDestructor(T) { enum hasOwnDestructor = declares!(T, "__dtor"); }

private enum bool declaresHook(T) = hasFinalize!T || hasMoveTo!T || hasCopyTo!T || hasDestructor!T || hasPostblit!T;

// `tupleof` holds an instance's fields, so static fields, which no instance holds, are left out.
private enum bool fieldsBitMoveable(T) = () {
	bool all = true;
	static foreach (i; 0 .. T.tupleof.length)
		if (!isBitMoveable!(typeof(T.tupleof[i]))) all = false;
	return all;
}();

private template hasAnyMoveTo(T) {
	static if (hasMoveTo!T) {
		enum hasAnyMoveTo = true;
	} else static if (is(T == struct)) {
		enum hasAnyMoveTo = () {
			bool found = false;
			static foreach (i; 0 .. T.tupleof.length)
				if (hasAnyMoveTo!(typeof(T.tupleof[i]))) found = true;
			return found;
		}();
	} else static if (is(T == U[N], U, size_t N)) {
		enum hasAnyMoveTo = hasAnyMoveTo!U;
	} else {
		enum hasAnyMoveTo = false;
	}
}

private template composed(T) {
	static if (is(T == struct))
		enum composed = !isBitMoveable!T && !hasFinalize!T && !hasOwnDestructor!T;
	else static if (is(T == U[N], U, size_t N))
		enum composed = !isBitMoveable!U;
	else
		enum composed = false;
}

private template copiesByParts(T) {
	static if (is(T == struct))
		enum copiesByParts = composed!T && !hasCopyTo!T && !hasOwnPostblit!T;
	else static if (is(T == U[N], U, size_t N))
		enum copiesByParts = !isBitMoveable!U;
	else
		enum copiesByParts = false;
}

// bounded: the nesting of `T`'s fields and elements, at compile time
// Copies `source` into `destination` one part at a time; on a refusal it ends every other part and zeroes `destination`, so it is empty.
private bool copyParts(T)(ref T destination, ref T source) @trusted {
	static if (is(T == struct)) {
		static foreach (part; 0 .. T.tupleof.length) {
			if (!copyInto(destination.tupleof[part], source.tupleof[part])) {
				static foreach (other; 0 .. T.tupleof.length)
					static if (other != part) endLifetime(destination.tupleof[other]);
				core.stdc.string.memset(&destination, 0, T.sizeof);
				return false;
			}
		}
	} else {
		foreach (part; 0 .. T.length) {
			if (!copyInto(destination[part], source[part])) {
				foreach (other; 0 .. T.length)
					if (other != part) endLifetime(destination[other]);
				core.stdc.string.memset(&destination, 0, T.sizeof);
				return false;
			}
		}
	}
	return true;
}

private template hasPadding(T) {
	static if (is(T == struct)) {
		enum bool hasPadding = () {
			bool[T.sizeof] covered;
			static foreach (i; 0 .. T.tupleof.length) {
				if (hasPadding!(typeof(T.tupleof[i]))) return true;
				foreach (offset; T.tupleof[i].offsetof .. T.tupleof[i].offsetof + typeof(T.tupleof[i]).sizeof)
					covered[offset] = true;
			}
			foreach (isCovered; covered)
				if (!isCovered) return true;
			return false;
		}();
	} else static if (is(T == U[N], U, size_t N)) {
		enum bool hasPadding = N > 0 && hasPadding!U;
	} else {
		enum bool hasPadding = false;
	}
}

private struct FieldBytes(T) {
	align(T.alignof) ubyte[T.sizeof] bytes;
}

private FieldBytes!T fieldBytes(T)(ref const T value) @trusted {
	FieldBytes!T out_;
	core.stdc.string.memcpy(out_.bytes.ptr, &value, T.sizeof);
	normalizePadding(*cast(T*) out_.bytes.ptr);
	return out_;
}

// wrapper: adapts endLifetime to Finalizer, the hook a container needs to end an element whose type it does not know
private void finalizeSlot(T)(inout ubyte[] slot) @trusted {
	assert(slot.length == T.sizeof, "a slot holds exactly one T");

	// Containers align to at most fp.pointer.maxAlignment, so a type asking for more is aligned only that far.
	enum expectedAlign = T.alignof < fp.pointer.maxAlignment ? T.alignof : fp.pointer.maxAlignment;
	assert(cast(size_t) slot.ptr % expectedAlign == 0, "a slot is aligned for T, up to maxAlignment");

	endLifetime(*cast(T*) slot.ptr);
}

private void freeOwned(T)(T* pointer) @trusted {
	if (pointer is null) return;
	switch (fp.pointer.pointerType(pointer)) {
		case fp.pointer.PointerType.heap:
			fp.pointer.free(pointer);
			break;
		case fp.pointer.PointerType.dynarray:
			auto array = fp.dynarray.DynamicArray!T(pointer);
			fp.dynarray.free(array);
			break;
		case fp.pointer.PointerType.hashTable:
			auto table = fp.hashtable.HashTable!T(pointer);
			fp.hashtable.free(table);
			break;
		default:
			break;
	}
}

// A copy of what `pointer` owns, or null if a copy was refused or `pointer` is a stack pointer, which is not owned.
private T* cloneOwned(T)(T* pointer) @trusted {
	if (pointer is null) return null;
	switch (fp.pointer.pointerType(pointer)) {
		case fp.pointer.PointerType.heap:
			immutable count = fp.pointer.size(pointer);
			T* copy = fp.pointer.allocate!T(count);
			if (copy is null) return null;
			if (!copyRange(copy, pointer, count)) {
				fp.pointer.free(copy);
				return null;
			}

			assert(fp.pointer.size(copy) == count, "a heap copy holds as many elements as the original");
			return copy;
		case fp.pointer.PointerType.dynarray:
			return fp.dynarray.clone(fp.dynarray.DynamicArray!T(pointer)).ptr;
		case fp.pointer.PointerType.hashTable:
			return fp.hashtable.clone(fp.hashtable.HashTable!T(pointer)).ptr;
		default:
			return null;
	}
}

private size_t ownedCount(T)(const(T)* pointer) @trusted {
	const(void)* raw = cast(const(void)*) pointer;
	switch (fp.pointer.pointerType(raw)) {
		case fp.pointer.PointerType.hashTable:
			size_t count = 0;
			foreach (element; fp.hashtable.occupied(fp.hashtable.HashTable!T(cast(T*) pointer)))
				++count;
			return count;
		case fp.pointer.PointerType.heap:
		case fp.pointer.PointerType.stack:
		case fp.pointer.PointerType.dynarray:
			return fp.pointer.size(raw);
		default:
			return 0;
	}
}

private const(T)[] ownedElements(T)(const(T)* pointer) @trusted {
	return pointer is null ? null : pointer[0 .. ownedCount(pointer)];
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	static import fp.string;
	static import fp.testing;

	private __gshared int finalizeCount = 0;

	private struct Counted {
		int* data;

		void finalize() @nogc nothrow {
			if (data is null) return;
			++finalizeCount;
			data = null;
		}

		void copyTo(ref Counted destination) @nogc nothrow { destination.data = data; }
	}

	private struct Deep {
		int* data;

		this(this) @nogc nothrow { data = data is null ? null : cast(int*) 1; }

		void finalize() @nogc nothrow {
			if (data is null) return;
			++finalizeCount;
			data = null;
		}
	}

	private struct Movable {
		int* data;

		void moveTo(ref Movable to) @nogc nothrow {
			to.data = data;
			data = null;
		}
	}
}

@system unittest {
	static assert(isBitMoveable!int, "an int's lifetime is its bytes");
	static assert(isBitMoveable!long, "a long's lifetime is its bytes");
	static assert(isBitMoveable!(char[8]), "a static array of chars has no lifetime");
	static assert(isBitMoveable!(const char*), "a pointer is an address");
	// A pointer is an address, whatever its pointee declares: freeing a list of them must not finalize what they point at.
	static assert(isBitMoveable!(Counted*), "a pointer to a lifetime type is still an address");
	static assert(isBitMoveable!(Owned!int*), "a pointer to an owning handle is still an address");
	Counted pointee, twin;
	Counted* at = &pointee;
	assert(equal(at, &pointee), "pointers to the same object are equal");
	assert(!equal(at, &twin), "pointers to different objects differ, whatever the pointees hold");
	assert(contentHash(at) == contentHash(&pointee), "equal pointers hash alike");
	static assert(isBitMoveable!(ubyte[3]), "a static array of bytes has no lifetime");
	static assert(!isBitMoveable!Counted, "finalize gives a lifetime");
	static assert(!isBitMoveable!(Counted[2]), "an array of lifetime types has a lifetime");
	static assert(!isBitMoveable!(Counted[2][3]), "nested arrays of lifetime types have a lifetime");
	struct Plain { int count; Counted counted; }
	static assert(!isBitMoveable!Plain, "a field with a lifetime gives one to its struct");
	struct OnlyMove {
		int* data;

		void moveTo(ref OnlyMove to) @nogc nothrow {
			to.data = data;
			data = null;
		}
	}
	static assert(!isBitMoveable!OnlyMove, "moveTo gives a lifetime");
	struct OnlyCopy { int* data; void copyTo(ref OnlyCopy to) @nogc nothrow { to.data = data; } }
	static assert(!isBitMoveable!OnlyCopy, "copyTo gives a lifetime");
	struct WithPostblit { int value; this(this) @nogc nothrow {} }
	static assert(!isBitMoveable!WithPostblit, "a postblit gives a lifetime");
	struct WithDestructor { int value; ~this() @nogc nothrow {} }
	static assert(!isBitMoveable!WithDestructor, "a destructor gives a lifetime");
	struct Nested { WithDestructor inner; }
	static assert(!isBitMoveable!Nested, "a field's destructor gives a lifetime");

	// A static field belongs to no instance, so it gives the struct no lifetime.
	struct WithStatic { int value; static fp.string.String registry; }
	static assert(isBitMoveable!WithStatic, "a static field gives an instance no lifetime");

	// The hooks these types declare are the ones `moveInto` and `copyInto` use.
	OnlyMove from;
	from.data = cast(int*) 1;
	OnlyMove to;
	moveInto(to, from);
	assert(to.data == cast(int*) 1, "moveTo moved the pointer across");
	assert(from.data is null, "moveTo emptied the source");
	OnlyCopy source;
	source.data = cast(int*) 2;
	OnlyCopy destination;
	destination.data = cast(int*) 3;
	assert(copyInto(destination, source), "a copyTo returning nothing always succeeds");
	assert(destination.data == source.data, "copyTo copied the pointer across");

	struct FailingCopy {
		int* data;
		bool copyTo(ref FailingCopy to) @nogc nothrow { return false; }
	}
	FailingCopy failingSource, failingDestination;
	assert(!copyInto(failingDestination, failingSource), "copyInto reports a copyTo that fails");

	auto ownedText = Owned!char(fp.string.clone("hello").get.ptr);
	scope(exit) ownedText.finalize();
	auto previous = fp.testing.limitAllocations(0);
	Owned!char ownedCopy;
	assert(!copyInto(ownedCopy, ownedText), "copying an owned string is refused when nothing may be allocated");
	fp.testing.restoreAllocator(previous);
}

@system unittest {
	// Hooks reached only through `alias this` belong to the field, not to the struct, so every field keeps its own lifetime.
	static struct Forwarding { fp.string.String name; fp.dynarray.DynamicArray!int numbers; alias name this; }
	static assert(!isBitMoveable!Forwarding, "the fields give the struct a lifetime");
	Forwarding first, second;
	first.name = fp.string.clone("a").get;
	assert(fp.dynarray.pushBack(first.numbers, 1), "a small push succeeds");
	second.name = fp.string.clone("a").get;
	assert(fp.dynarray.pushBack(second.numbers, 2), "a small push succeeds");
	assert(!equal(first, second), "the arrays differ, so the structs differ, though the forwarded names match");
	assert(contentHash(first) != contentHash(second), "the arrays enter the hash too");

	Forwarding moved;
	moveInto(moved, first);
	assert(first.numbers.isNull, "moving emptied the source's array");
	assert(moved.numbers[0] == 1, "moving carried the array across");
	Forwarding duplicate;
	assert(copyInto(duplicate, moved), "a small copy succeeds");
	assert(duplicate.numbers.ptr !is moved.numbers.ptr, "copying copied the array, not only the forwarded name");
	assert(equal(duplicate, moved), "a copy equals its original");
	endLifetime(second);
	endLifetime(moved);
	endLifetime(duplicate);
	assert(second.numbers.isNull, "ending the struct freed its array as well as its name");
	assert(duplicate.name.isNull, "ending the struct freed its name");

	// A union cannot tell which member is live, so it is ended through its own hooks or not at all.
	static union WithFinalize {
		int value;
		void finalize() @nogc nothrow { ++finalizeCount; }
		bool copyTo(ref WithFinalize to) @nogc nothrow { to.value = value; return true; }
	}
	static assert(!isBitMoveable!WithFinalize, "a union's own hooks give it a lifetime");
	finalizeCount = 0;
	WithFinalize[2] unions;
	endLifetimes(unions.ptr, 2);
	assert(finalizeCount == 2, "ending a range runs a union's finalize");
	WithFinalize copied;
	unions[0].value = 7;
	assert(copyInto(copied, unions[0]), "copying a union through its copyTo succeeds");
	assert(copied.value == 7, "a union's copyTo chose what to copy");
	static union Ambiguous { int value; fp.string.String text; }
	static assert(!isBitMoveable!Ambiguous, "a member with a lifetime gives the union one");
	static assert(!__traits(compiles, endLifetime(*cast(Ambiguous*) null)), "a union with a lifetime but no finalize is rejected");
	static assert(!__traits(compiles, copyInto(*cast(Ambiguous*) null, *cast(Ambiguous*) null)), "a union with a lifetime but no copyTo is rejected");
	static union Bytes { int value; float real_; }
	static assert(isBitMoveable!Bytes, "a union of plain data has no lifetime");
}

@system unittest {
	static assert(!isBitMoveable!(Owned!int), "an owning handle has a lifetime");

	Owned!int numbers = Owned!int(fp.pointer.allocate!int(3));
	numbers[0] = 1;
	numbers[2] = 3;
	assert(fp.pointer.size(numbers) == 3, "Owned forwards to its fat pointer's size");
	assert(numbers[2] == 3, "Owned indexes through to its elements");

	Owned!int moved;
	moveInto(moved, numbers);
	assert(numbers.pointer is null, "moving emptied the source");
	assert(moved[2] == 3, "moving carried the elements across");

	Owned!int copied;
	assert(copyInto(copied, moved), "a small copy succeeds");
	assert(copied.pointer !is moved.pointer, "a copy has its own allocation");
	assert(copied[0] == 1, "a copy holds the original's first element");
	assert(copied[2] == 3, "a copy holds the original's last element");
	endLifetime(copied);
	assert(copied.pointer is null, "ending an owning handle nulls it");

	// Typed handles (`DynamicArray!T`, `HashTable!T`) manage their own lifetimes directly without `Owned`.
	auto array = fp.dynarray.create!int(2);
	array[0] = 1;
	array[1] = 2;
	fp.dynarray.DynamicArray!int arrayTwin;
	assert(copyInto(arrayTwin, array), "a small array copy succeeds");
	assert(arrayTwin.ptr !is array.ptr, "an array copy has its own allocation");
	assert(equal(arrayTwin, array), "an array copy equals its original");
	assert(contentHash(arrayTwin) == contentHash(array), "an array copy hashes like its original");
	endLifetime(arrayTwin);
	endLifetime(array);
	assert(array.isNull, "ending an array nulls its handle");

	// A stack `Array` is not ours to free, and a null handle ends nothing.
	fp.pointer.Array!(int, 2) stackArray;
	stackArray[0] = 1;
	Owned!int borrowed = Owned!int(stackArray.ptr);
	Owned!int notCopied;
	assert(!copyInto(notCopied, borrowed), "Owned cannot copy a stack pointer");
	assert(notCopied.pointer is null, "a failed copy leaves the destination null");
	assert(stackArray[0] == 1, "a failed copy leaves the stack array alone");
	endLifetime(borrowed);
	assert(borrowed.pointer is null, "ending a borrowed stack pointer nulls the handle");
	assert(stackArray[0] == 1, "ending a borrowed stack pointer leaves the array alone");

	// A hash table is owned and copied directly through `HashTable!T`.
	auto table = fp.hashtable.create!int();
	assert(!table.isNull, "creating a small table succeeds");
	assert(fp.hashtable.insert(fp.hashtable.Set!int(), table, 7) !is null, "inserting into a small table succeeds");
	fp.hashtable.HashTable!int twin;
	assert(copyInto(twin, table), "a small table copy succeeds");
	assert(twin.ptr !is table.ptr, "a table copy has its own allocation");
	assert(fp.hashtable.contains(fp.hashtable.Set!int(), twin, 7), "a table copy holds the original's key");
	assert(equal(twin, table), "a table copy equals its original");
	assert(contentHash(twin) == contentHash(table), "a table copy hashes like its original");
	fp.hashtable.HashTable!int movedTable;
	moveInto(movedTable, twin);
	assert(twin.isNull, "moving a table nulls the source handle");
	assert(fp.hashtable.contains(fp.hashtable.Set!int(), movedTable, 7), "a moved table keeps its keys");
	endLifetime(movedTable);

	auto reordered = fp.hashtable.create!int();
	foreach (key; [9, 7])
		assert(fp.hashtable.insert(fp.hashtable.Set!int(), reordered, key) !is null, "inserting into a small table succeeds");
	assert(fp.hashtable.insert(fp.hashtable.Set!int(), table, 9) !is null, "inserting into a small table succeeds");
	assert(equal(table, reordered), "tables with the same keys in another order are equal");
	assert(contentHash(table) == contentHash(reordered), "tables with the same keys hash alike, whatever the order");
	assert(fp.hashtable.insert(fp.hashtable.Set!int(), reordered, 8) !is null, "inserting into a small table succeeds");
	assert(!equal(table, reordered), "a table with an extra key differs");
	endLifetime(reordered);
	endLifetime(table);

	Owned!int sequence = Owned!int(fp.dynarray.create!int(2).ptr);
	Owned!int heap = Owned!int(fp.pointer.allocate!int(2));
	sequence[0] = 1;
	heap[0] = 1;
	sequence[1] = 2;
	heap[1] = 2;
	assert(equal(sequence, heap), "a dynarray and a heap pointer holding the same elements are equal");
	assert(contentHash(sequence) == contentHash(heap), "equal owned sequences hash alike");
	heap[1] = 3;
	assert(!equal(sequence, heap), "owned sequences differing in one element differ");
	struct Id { uint value; }
	auto ids = Owned!Id(fp.dynarray.create!Id(1).ptr);
	auto twinIds = Owned!Id(fp.dynarray.create!Id(1).ptr);
	ids[0] = Id(4);
	twinIds[0] = Id(4);
	assert(equal(ids, twinIds), "owned sequences of equal structs are equal");
	assert(contentHash(ids) == contentHash(twinIds), "owned sequences of equal structs hash alike");
	endLifetime(ids);
	endLifetime(twinIds);
	struct Holder { Owned!int items; int weight; }
	auto emptied = Holder(Owned!int(fp.dynarray.create!int(0).ptr), 1);
	assert(equal(Holder(Owned!int.init, 1), emptied), "a null handle equals an empty container");
	assert(!equal(Holder(Owned!int.init, 2), emptied), "the other fields still count");
	endLifetime(emptied);
	endLifetime(sequence);
	endLifetime(heap);

	Owned!int none;
	endLifetime(none);
	fp.pointer.free(moved.pointer);
}

@system unittest {
	static fp.hashtable.HashTable!int tableOf(int first, int second) {
		auto table = fp.hashtable.create!int();
		assert(!table.isNull, "creating a small table succeeds");
		assert(fp.hashtable.insert(fp.hashtable.Set!int(), table, first) !is null, "inserting into a small table succeeds");
		assert(fp.hashtable.insert(fp.hashtable.Set!int(), table, second) !is null, "inserting into a small table succeeds");
		return table;
	}
	auto threeFive = Owned!int(tableOf(3, 5).ptr), fiveThree = Owned!int(tableOf(5, 3).ptr), threeFour = Owned!int(tableOf(3, 4).ptr);
	scope(exit) {
		endLifetime(threeFive);
		endLifetime(fiveThree);
		endLifetime(threeFour);
	}
	assert(ownedCount(threeFive.pointer) == 2, "an owned table counts its occupied slots");
	assert(equal(threeFive, fiveThree), "owned tables with the same keys are equal");
	assert(contentHash(threeFive) == contentHash(fiveThree), "owned tables with the same keys hash alike");
	assert(!equal(threeFive, threeFour), "owned tables with different keys differ");

	Owned!int copy;
	assert(copyInto(copy, threeFive), "a small owned table copy succeeds");
	assert(copy.pointer !is threeFive.pointer, "an owned table copy has its own allocation");
	assert(equal(copy, threeFive), "an owned table copy equals its original");
	endLifetime(copy);
	assert(copy.pointer is null, "ending an owning handle nulls it");

	static struct Refusing {
		int value;
		bool copyTo(ref Refusing destination) @nogc nothrow { return false; }
	}
	auto refusing = Owned!Refusing(fp.pointer.allocate!Refusing(2));
	assert(refusing.pointer !is null, "a small allocation succeeds");
	scope(exit) endLifetime(refusing);
	Owned!Refusing notCopied;
	assert(!copyInto(notCopied, refusing), "a refused element copy fails the whole copy");
	assert(notCopied.pointer is null, "a failed copy leaves the destination null");

	// A handle cannot be copied onto itself or onto another handle to the same allocation.
	static if (fp.testing.catchesAborts) {
		Owned!int original = Owned!int(fp.pointer.allocate!int(1));
		scope(exit) endLifetime(original);
		Owned!int alias_ = original;
		assert(fp.testing.aborts(() { cast(void) original.copyTo(alias_); }), "copying onto a handle sharing the allocation is rejected");
		assert(fp.testing.aborts(() { cast(void) original.copyTo(original); }), "copying a handle onto itself is rejected");
	}
}

@system unittest {
	// `finalize` is the convention; a D destructor is reached through the compiler's `__xdtor`.
	finalizeCount = 0;
	Counted counted;
	counted.data = cast(int*) 1;
	endLifetime(counted);
	assert(counted.data is null, "finalize emptied the value");
	assert(finalizeCount == 1, "finalize ran once");
	endLifetime(counted);
	assert(finalizeCount == 1, "ending an empty value releases nothing");

	struct DestructorCounted {
		int* data;
		int generation;

		~this() @nogc nothrow {
			if (data is null) return;
			++finalizeCount;
			data = null;
		}
	}
	DestructorCounted destructed;
	destructed.data = cast(int*) 2;
	destructed.generation = 3;
	endLifetime(destructed);
	assert(destructed.data is null, "the destructor released the data");
	assert(destructed.generation == 0, "a destructor-ended value is zeroed, so it is empty");
	assert(finalizeCount == 2, "the destructor ran once");
	endLifetime(destructed);
	assert(finalizeCount == 2, "ending an empty value releases nothing");
}

@system unittest {
	Counted from, to;
	from.data = cast(int*) 1;
	to.data = cast(int*) 2;
	finalizeCount = 0;
	moveInto(to, from);
	assert(to.data == cast(int*) 1, "the destination holds the moved value");
	assert(from.data is null, "the source is left empty");
	assert(finalizeCount == 1, "the destination's old value was ended");

	// Moving into an empty slot ends nothing.
	Counted empty;
	moveInto(empty, to);
	assert(to.data is null, "the source is left empty");
	assert(empty.data == cast(int*) 1, "the destination holds the moved value");
	assert(finalizeCount == 1, "an empty destination ends nothing");

	// A bit-moveable move is a plain copy, and the source keeps its bytes.
	int source;
	int destination;
	source = 3;
	destination = 5;
	moveInto(destination, source);
	assert(source == 3, "a bit-moveable source keeps its bytes");
	assert(destination == 3, "a bit-moveable move copies the bytes");
}

@system unittest {
	Counted from, to;
	from.data = cast(int*) 1;
	to.data = cast(int*) 2;
	finalizeCount = 0;
	assert(copyInto(to, from), "a copyTo returning nothing always succeeds");
	assert(to.data == cast(int*) 1, "the destination holds the copy");
	assert(finalizeCount == 1, "the destination's old value was ended");

	// A postblit runs on assignment, so a copy of `Deep` is deep.
	Deep first, second;
	first.data = cast(int*) 1;
	second.data = cast(int*) 2;
	finalizeCount = 0;
	assert(copyInto(second, first), "a postblit copy always succeeds");
	assert(second.data == cast(int*) 1, "the postblit ran on the copy");
	assert(finalizeCount == 1, "the destination's old value was ended");

	// A type with both `finalize` and `~this` is ended by `finalize`, not by the destructor assignment would run.
	struct Both {
		int* data;

		void finalize() @nogc nothrow {
			if (data is null) return;
			++finalizeCount;
			data = null;
		}

		~this() @nogc nothrow {}
	}
	Both live, fresh;
	live.data = cast(int*) 3;
	fresh.data = cast(int*) 4;
	finalizeCount = 0;
	assert(copyInto(live, fresh), "an assignment copy always succeeds");
	assert(finalizeCount == 1, "finalize ended the destination's old value");
	assert(live.data == cast(int*) 4, "the destination holds the copy");

	int left;
	int right;
	left = 1;
	right = 2;
	assert(copyInto(right, left), "a bit-moveable copy always succeeds");
	assert(right == 1, "a bit-moveable copy copies the bytes");
}

@system unittest {
	static int ended = 0, copied = 0;
	static struct Part {
		int* data;

		void finalize() @nogc nothrow {
			if (data !is null) ++ended;
			data = null;
		}

		void copyTo(ref Part destination) @nogc nothrow {
			++copied;
			destination.data = data;
		}
	}
	static struct Aliasing {
		int* data;

		void finalize() @nogc nothrow {
			if (data !is null) ++ended;
			data = null;
		}
	}
	static struct Whole { int plain; Part part; Part[2] pair; Aliasing view; }
	static assert(!isBitMoveable!Whole, "fields with lifetimes give the struct one");

	Whole original;
	original.plain = 1;
	original.part.data = cast(int*) 1;
	original.pair[1].data = cast(int*) 2;
	original.view.data = cast(int*) 3;

	Whole duplicate;
	assert(copyInto(duplicate, original), "copying by parts succeeds when every part copies");
	assert(copied == 3, "every part with a copyTo was copied through it");
	assert(duplicate.plain == 1, "a plain field is copied by its bytes");
	assert(duplicate.part.data == cast(int*) 1, "a part was copied through its copyTo");
	assert(duplicate.view.data == cast(int*) 3, "a part without copyTo is copied by assignment");
	discardCopy(duplicate);
	assert(ended == 2, "discarding a copy ends the parts that own their copies");
	assert(duplicate.part.data is null, "a deep-copied part was ended");
	assert(duplicate.view.data is null, "an aliasing part was zeroed");

	endLifetime(original);
	assert(ended == 5, "ending the whole ended every live part");
	assert(original.part.data is null, "a part was emptied");
	assert(original.pair[1].data is null, "an array element was emptied");
	assert(original.view.data is null, "the aliasing part was emptied");
	assert(original.plain == 1, "a part without a lifetime keeps its bytes");
	endLifetime(original);
	assert(ended == 5, "ending an empty value releases nothing");

	// A refused part ends the parts copied before it and leaves the destination empty, in a struct and in a static array.
	static struct Pair { Owned!int first; Owned!int second; }
	Pair source, destination;
	source.first = Owned!int(fp.pointer.allocate!int(1));
	source.second = Owned!int(fp.pointer.allocate!int(1));
	assert(source.first.pointer !is null, "a small allocation succeeds");
	assert(source.second.pointer !is null, "a small allocation succeeds");
	scope(exit) endLifetime(source);
	Owned!int[2] sources = [Owned!int(fp.pointer.allocate!int(1)), Owned!int(fp.pointer.allocate!int(1))];
	Owned!int[2] destinations;
	assert(sources[0].pointer !is null, "a small allocation succeeds");
	assert(sources[1].pointer !is null, "a small allocation succeeds");
	scope(exit) endLifetime(sources);
	auto previous = fp.testing.limitAllocations(1);
	immutable refusedStruct = !copyInto(destination, source);
	fp.testing.restoreAllocator(previous);
	previous = fp.testing.limitAllocations(1);
	immutable refusedArray = !copyInto(destinations, sources);
	fp.testing.restoreAllocator(previous);
	assert(refusedStruct, "a struct copy fails when its second part is refused");
	assert(destination.first.pointer is null, "the part copied before the refusal was ended");
	assert(destination.second.pointer is null, "the refused part is left empty");
	assert(refusedArray, "an array copy fails when its second element is refused");
	assert(destinations[0].pointer is null, "the element copied before the refusal was ended");
	assert(destinations[1].pointer is null, "the refused element is left empty");

	// Refused at the first part, the parts after it are ended too.
	previous = fp.testing.limitAllocations(0);
	immutable refusedFirstOfStruct = !copyInto(destination, source);
	immutable refusedFirstOfArray = !copyInto(destinations, sources);
	fp.testing.restoreAllocator(previous);
	assert(refusedFirstOfStruct, "a struct copy fails when its first part is refused");
	assert(destination.first.pointer is null, "the refused first part is left empty");
	assert(destination.second.pointer is null, "the part after the refusal is empty");
	assert(refusedFirstOfArray, "an array copy fails when its first element is refused");
	assert(destinations[0].pointer is null, "the refused first element is left empty");
	assert(destinations[1].pointer is null, "the element after the refusal is empty");
}

@system unittest {
	static struct Mover {
		int* data;

		void moveTo(ref Mover to) @nogc nothrow {
			to.data = data;
			data = null;
		}
	}
	static struct Carrier { int plain; Mover mover; }
	static assert(!isBitMoveable!Carrier, "a field with moveTo gives the struct a lifetime");
	static assert(hasAnyMoveTo!Carrier, "a field's moveTo is found");
	static assert(hasAnyMoveTo!(Mover[2]), "an element's moveTo is found");
	Carrier from = Carrier(1, Mover(cast(int*) 2)), to;
	moveInto(to, from);
	assert(to.plain == 1, "a plain field moves by its bytes");
	assert(to.mover.data == cast(int*) 2, "a field moves through its moveTo");
	assert(from.mover.data is null, "the moved-from field is emptied");
	Mover[2] movers = [Mover(cast(int*) 3), Mover(cast(int*) 4)];
	Mover[2] moved;
	moveInto(moved, movers);
	assert(moved[0].data == cast(int*) 3, "the first element moved");
	assert(moved[1].data == cast(int*) 4, "the second element moved");
	assert(movers[0].data is null, "the first source element is emptied");
	assert(movers[1].data is null, "the second source element is emptied");

	static struct Handle {
		int* data;
		~this() @nogc nothrow { data = null; }
	}
	static struct Holder { Handle handle; int count; }
	Holder original = Holder(Handle(cast(int*) 5), 6);
	Holder copy = original;
	discardBitCopy(copy);
	assert(copy.handle.data is null, "an aliasing part of the copy is zeroed");
	assert(copy.count == 6, "a plain part of the copy is left alone");
	assert(original.handle.data == cast(int*) 5, "the original keeps what it shares with the copy");
	Holder[2] copies = [original, original];
	discardBitCopy(copies);
	assert(copies[0].handle.data is null, "every copy in an array is zeroed");
	assert(copies[1].handle.data is null, "every copy in an array is zeroed");
	assert(original.handle.data == cast(int*) 5, "the original keeps what it shares with the copies");
}

@system unittest {
	Counted one, two;
	one.data = cast(int*) 1;
	two.data = cast(int*) 2;
	finalizeCount = 0;
	swapInto(one, two);
	assert(one.data == cast(int*) 2, "the first value took the second's");
	assert(two.data == cast(int*) 1, "the second value took the first's");
	assert(finalizeCount == 0, "swapping ends nothing");
	swapInto(one, one);
	assert(one.data == cast(int*) 2, "swapping a value with itself changes nothing");

	int left;
	int right;
	left = 1;
	right = 2;
	swapInto(left, right);
	assert(left == 2, "bit-moveable values swap their bytes");
	assert(right == 1, "bit-moveable values swap their bytes");

	Movable firstMover, secondMover;
	firstMover.data = cast(int*) 1;
	secondMover.data = cast(int*) 2;
	swapInto(firstMover, secondMover);
	assert(firstMover.data == cast(int*) 2, "moveTo types swap through moveTo");
	assert(secondMover.data == cast(int*) 1, "moveTo types swap through moveTo");
}

@system unittest {
	// `copy` moves bytes between overlapping slices either way.
	int[5] numbers = [1, 2, 3, 4, 5];
	copy(numbers[0 .. 3], numbers[2 .. 5]);
	assert(numbers == [3, 4, 5, 4, 5], "an overlapping copy downward reads before it writes");
	copy(numbers[2 .. 5], numbers[0 .. 3]);
	assert(numbers == [3, 4, 3, 4, 5], "an overlapping copy upward reads before it writes");
	copy(numbers[0 .. 0], numbers[5 .. 5]);
	static assert(__traits(compiles, copy((int[]).init, (int[]).init)), "copy takes plain data");
	static assert(!__traits(compiles, copy((Counted[]).init, (Counted[]).init)), "copy refuses a type with a lifetime");

	// `fill` sets one-byte elements of any type, structs and empty slices, and refuses a type with a lifetime of its own.
	static struct Plain { int first, second; }
	char[3] letters = "abc";
	fill(letters[0 .. 2], 'z');
	fill(letters[3 .. 3], 'q');
	assert(letters == "zzc", "fill set only the slice it was given");
	Plain[2] filled;
	fill(filled[], Plain(5, 6));
	assert(filled[0] == Plain(5, 6), "fill set the first struct");
	assert(filled[1] == Plain(5, 6), "fill set the last struct");
	static assert(__traits(compiles, fill(filled[], Plain.init)), "fill takes plain structs");
	static assert(!__traits(compiles, fill((Counted[]).init, Counted.init)), "fill refuses a type with a lifetime");
}

@system unittest {
	Counted[4] slots;
	for (size_t i; i < 4; ++i)
		slots[i].data = cast(int*) (i + 1);
	finalizeCount = 0;
	endLifetimes(slots.ptr, 2);
	assert(finalizeCount == 2, "both elements in the range were ended");
	assert(slots[0].data is null, "an ended element is empty");
	assert(slots[1].data is null, "an ended element is empty");
	assert(slots[2].data == cast(int*) 3, "elements past the range are left alone");
	endLifetimes(slots.ptr, 0);
	assert(finalizeCount == 2, "an empty range ends nothing");

	Counted spare;
	spare.data = cast(int*) 9;
	emptySlots(&spare, 1);
	assert(spare.data is null, "emptySlots zeroes a lifetime type");
	int raw = 7;
	emptySlots(&raw, 1);
	assert(raw == 7, "emptySlots leaves a bit-moveable type alone");
}

@system unittest {
	Counted[4] source, destination;
	for (size_t i; i < 4; ++i)
		source[i].data = cast(int*) (i + 1);
	destination[0].data = cast(int*) 20;
	finalizeCount = 0;
	moveRange(destination.ptr, source.ptr, 4);
	assert(finalizeCount == 1, "the one live destination element was ended");
	foreach (i; 0 .. 4) {
		assert(destination[i].data == cast(int*) (i + 1), "every element moved across");
		assert(source[i].data is null, "every source element was emptied");
	}

	Counted[2] copyDestination;
	copyDestination[0].data = cast(int*) 30;
	finalizeCount = 0;
	assert(copyRange(copyDestination.ptr, destination.ptr, 2), "copying through copyTo succeeds");
	assert(finalizeCount == 1, "the one live destination element was ended");
	assert(copyDestination[0].data == cast(int*) 1, "the first element was copied");
	assert(copyDestination[1].data == cast(int*) 2, "the second element was copied");

	struct PartlyFailing {
		int* data;

		bool copyTo(ref PartlyFailing to) @nogc nothrow {
			to.data = data;
			return data !is null;
		}
	}
	PartlyFailing[3] failing = [PartlyFailing(cast(int*) 40), PartlyFailing(null), PartlyFailing(cast(int*) 41)];
	PartlyFailing[3] partial = [PartlyFailing.init, PartlyFailing.init, PartlyFailing(cast(int*) 42)];
	assert(!copyRange(partial.ptr, failing.ptr, 3), "copyRange stops at the first failed copy");
	assert(partial[0].data == cast(int*) 40, "elements before the failure are copied");
	assert(partial[1].data is null, "the failed element is left empty");
	assert(partial[2].data == cast(int*) 42, "elements after the failure keep what they held");

	int[3] ints = [1, 2, 3];
	int[3] out_;
	moveRange(out_.ptr, ints.ptr, 3);
	assert(out_ == [1, 2, 3], "a bit-moveable range moves by its bytes");
}

@system unittest {
	static struct Inner { ubyte small; uint large; }
	static struct Outer { ubyte tag; Inner inner; Inner[2] pair; }
	Outer left, right;
	foreach (i; 0 .. Outer.sizeof)
		(cast(ubyte*) &left)[i] = 0xAA;
	left.tag = 1;
	left.inner = Inner(2, 3);
	left.pair = [Inner(4, 5), Inner(6, 7)];
	right.tag = 1;
	right.inner = Inner(2, 3);
	right.pair = [Inner(4, 5), Inner(6, 7)];
	assert(equal(left, right), "values with the same fields are equal whatever their padding holds");
	assert(contentHash(left) == contentHash(right), "values with the same fields hash alike whatever their padding holds");
	right.pair[1].large = 8;
	assert(!equal(left, right), "a differing nested field makes values differ");
	assert(equal(3, 3), "equal scalars are equal");
	assert(!equal(3, 4), "different scalars differ");
	assert(contentHash(3) == contentHash(3), "equal scalars hash alike");

	static struct Hooked {
		int value;
		int ignored;
		static bool equal(ref const Hooked first, ref const Hooked second) @nogc nothrow { return first.value == second.value; }
		static size_t contentHash(ref const Hooked hash) @nogc nothrow { return hash.value; }
	}
	assert(equal(Hooked(1, 2), Hooked(1, 3)), "a declared equal decides");
	assert(contentHash(Hooked(5, 9)) == 5, "a declared contentHash decides");

	static struct Text {
		char* data;
		void finalize() @nogc nothrow { data = null; }
		static bool equal(ref const Text first, ref const Text second) @nogc nothrow { return (first.data is null) == (second.data is null); }
		static size_t contentHash(ref const Text text) @nogc nothrow { return text.data is null ? 1 : 2; }
	}
	static struct Pair { Text name; int count; }
	static assert(!isBitMoveable!Pair, "a field with finalize gives the struct a lifetime");
	char[2] buffer;
	Pair first = Pair(Text(buffer.ptr), 3), second = Pair(Text(buffer.ptr + 1), 3);
	assert(equal(first, second), "composed values compare part by part through the parts' hooks");
	assert(contentHash(first) == contentHash(second), "composed values hash part by part through the parts' hooks");
	second.count = 4;
	assert(!equal(first, second), "a differing plain part makes composed values differ");
	Pair[2] both = [first, first];
	assert(equal(both, both), "arrays of composed values compare element by element");
	assert(contentHash(both) == contentHash(both), "arrays of composed values hash element by element");
	endLifetime(first);
	assert(first.name.data is null, "ending a composed value ends its parts");
}
