/// Open-addressing hopscotch hash table built on `fp.dynarray`, parameterized by a lightweight view struct that defines how keys are extracted, hashed, and compared.
/// Every element stays within `Config.neighborhoodSize` slots of its home bucket so lookups remain fast even at high load factors; inserts and `rehash` may relocate existing slots, so pointers into the table are only valid until the next of either.
///
/// Pass a view struct to hashing operations with:
/// - `Slot`: the stored slot type (either a full entry or an index/handle into external storage).
/// - `Key`: the lookup key type.
/// - `keyOf(ref const Slot)`: returns the key for a given slot.
/// - Optionally `hash(key)` and `equal(a, b)` (defaults to `fp.lifecycle.contentHash` and `fp.lifecycle.equal`).
///
/// Use `Set!T` when slots are their own keys.
/// Always construct tables with `create` and release them with `scope(exit) free(table)`: unlike a `DynamicArray`, a default-initialized `HashTable` cannot be inserted into.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 42) !is null);
/// assert(contains(Set!int(), table, 42));
/// assert(!contains(Set!int(), table, 7));
///
/// // A handle table: its slots are indices into names the caller keeps.
/// static struct ByName {
/// 	alias Slot = uint;
/// 	alias Key = const(char)[];
/// 	const(char[])[] names;
/// 	const(char)[] keyOf(ref const uint i) const @nogc nothrow { return names[i]; }
/// 	size_t hash(const(char)[] key) const @nogc nothrow { return cast(size_t) fp.algorithms.hashBytes(cast(const(ubyte)[]) key); }
/// 	bool equal(const(char)[] first, const(char)[] second) const @nogc nothrow { return first == second; }
/// }
/// static immutable string[] names = ["zero", "one"];
/// auto ids = create!uint();
/// scope(exit) free(ids);
/// assert(insert(ByName(names), ids, 0) !is null);
/// assert(insert(ByName(names), ids, 1) !is null);
/// assert(*find(ByName(names), ids, "one") == 1);
/// assert(find(ByName(names), ids, "two") is null);
/// ---
module fp.hashtable;

static import core.bitop;
static import core.stdc.string;
static import fp.algorithms;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
version(unittest) static import fp.testing;

public import fp.pointer : notFound;


@nogc nothrow:


// --- public types ------------------------------------------------------------

/// The largest `Config.neighborhoodSize`: each slot's bitmap word needs one bit per neighborhood offset, below `occupiedBit`.
///
/// Examples:
/// ---
/// Config config;
/// config.neighborhoodSize = maxNeighborhoodSize;
/// auto table = create!int(config);
/// scope(exit) free(table);
/// ---
enum size_t maxNeighborhoodSize = 31;

/// A slot's index in a table, as `positionOf` returns it and `removeAtPosition` and indexing take it; `fp.pointer.notFound` when there is none.
alias Position = size_t;

/// Whether `View` is a hash table view: it has `Slot`, `Key` and `keyOf`.
///
/// Params:
///   View = Type to test.
///
/// Examples:
/// ---
/// static assert(isView!(Set!int));
/// static assert(!isView!int);
/// ---
enum isView(View) = is(View.Slot) && is(View.Key) && is(typeof((ref View view, ref const View.Slot slot) => view.keyOf(slot)));

/// The view whose slots are their own keys, hashed and compared through `fp.lifecycle.contentHash` and `fp.lifecycle.equal`.
/// A `T` that owns memory must declare `contentHash` and `equal` for it.
///
/// Params:
///   T = Slot and key type.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 3) !is null);
/// assert(contains(Set!int(), table, 3));
/// ---
struct Set(T) {
	alias Slot = T; /// A slot holds its key.
	alias Key = T; /// Ditto

	// wrapper: isView protocol: a set slot is its own key
	/// The key slot `slot` holds: itself.
	///
	/// Params:
	///   slot = Slot whose key is wanted.
	///
	/// Returns: Read-only reference to `slot` itself as its key.
	///
	/// Examples:
	/// ---
	/// int value = 4;
	/// assert(Set!int().keyOf(value) is value);
	/// ---
	ref const(T) keyOf(return ref const T slot) const { return slot; }
}

/// How a table is sized.
///
/// Examples:
/// ---
/// Config config;
/// config.baseSize = 16;
/// auto table = create!int(config);
/// scope(exit) free(table);
/// assert(capacity(table) == 16);
/// ---
struct Config {
	size_t baseSize = 8; /// The minimum number of slots `create` allocates, rounded up to a power of two; must be greater than zero.
	/// How far past its home slot a slot's key may sit: from 1 to `maxNeighborhoodSize`.
	/// The widest lets a table fill to about 90% before it grows; 8 grows it at about half.
	size_t neighborhoodSize = maxNeighborhoodSize;
	size_t maxFailRetries = 8; /// How many times one insert may grow the table before giving up.
}

/// Whether `rehash` keeps every occupied slot or drops later duplicates whose keys became equal.
enum KeyUniqueness : ubyte {
	allowDuplicates, /// Keep every occupied slot.
	deduplicate, /// Keep only the first slot (in slot order) for each equal key, ending the rest.
}

/// A one-word handle to a hopscotch hash table of `S` slots.
/// Release it explicitly with `scope(exit) free(table)`; `fp.lifecycle` hooks let nested containers manage it automatically.
///
/// Params:
///   S = Slot type stored in the table.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) free(table);
/// assert(!table.isNull);
/// assert(valid(table));
/// ---
struct HashTable(S) {
	S* ptr = null; /// The slot storage, or null when unallocated.

	// wrapper: typed handle null predicate
	/// Whether the table has no allocation.
	///
	/// Returns: True if `ptr` is null (no allocation).
	@property bool isNull() const { return ptr is null; }

	/// Direct slot access and `fp.lifecycle` hooks.
	/// `copyTo` frees what `destination` held first, and on refusal leaves it null; `destination` must not be this table or share its allocation.
	///
	/// Params:
	///   index = Slot position.
	///
	/// Returns: Reference to the slot.
	///
	/// Examples:
	/// ---
	/// auto table = create!int();
	/// scope(exit) table.finalize();
	/// assert(insert(Set!int(), table, 7) !is null);
	/// immutable pos = positionOf(Set!int(), table, 7);
	/// assert(table[pos] == 7);
	/// ---
	ref inout(S) opIndex(Position index) inout @trusted {
		assert(index < fp.pointer.size(ptr), "index or range is within container bounds");

		return ptr[index];
	}

	// wrapper: fp.lifecycle hook that names `free` for this handle
	/// Ditto
	void finalize() @nogc nothrow { fp.hashtable.free(this); }

	/// Ditto
	///
	/// Params:
	///   destination = Destination table.
	void moveTo(ref HashTable!S destination) @nogc nothrow {
		assert(destination.ptr is null || destination.ptr !is ptr, "cannot move container onto itself");

		destination.ptr = ptr;
		ptr = null;
	}

	/// Ditto
	///
	/// Params:
	///   destination = Destination table, freed first.
	///
	/// Returns: True on success, or false on refusal leaving `destination` null.
	bool copyTo(ref HashTable!S destination) @nogc nothrow {
		assert(destination.ptr is null || destination.ptr !is ptr, "cannot copy container onto a handle to the same allocation");

		fp.hashtable.free(destination);
		if (ptr is null) return true;
		destination = fp.hashtable.clone(this);
		return destination.ptr !is null;
	}

	/// Ditto
	///
	/// Params:
	///   first = First table.
	///   second = Second table.
	///
	/// Returns: True if `first` and `second` contain equal occupied slots.
	static bool equal()(ref const HashTable!S first, ref const HashTable!S second) @nogc nothrow @trusted {
		if (first.ptr is second.ptr) return true;
		if (fp.hashtable.occupiedCount(first.ptr) != fp.hashtable.occupiedCount(second.ptr)) return false;

		foreach (ours; fp.hashtable.occupied(first)) {
			bool found = false;
			foreach (theirs; fp.hashtable.occupied(second)) {
				if (fp.lifecycle.equal(*ours, *theirs)) {
					found = true;
					break;
				}
			}
			if (!found) return false;
		}
		return true;
	}

	/// Ditto
	///
	/// Params:
	///   table = Target table.
	///
	/// Returns: Hash of the occupied slots.
	static size_t contentHash()(ref const HashTable!S table) @nogc nothrow @trusted {
		size_t sum = cast(size_t) fp.algorithms.chainStart;
		foreach (slot; fp.hashtable.occupied(table))
			sum += fp.lifecycle.contentHash(*slot);
		return sum;
	}
}

/// An input range over the occupied slots of a table, from `occupied`.
/// It yields a pointer to each slot, in slot order, mutable when the table is.
///
/// Params:
///   T = Slot type yielded by pointer.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 1) !is null);
/// HashtableIterator!int slots = occupied(table);
/// assert(!slots.empty);
/// assert(*slots.front == 1);
/// ---
struct HashtableIterator(T) {
	T* table; /// Slot storage being iterated.
	Position index; /// Current slot position.

	/// Input range primitives over occupied slots.
	///
	/// Returns: True when no occupied slots remain.
	///
	/// Examples:
	/// ---
	/// auto table = create!int();
	/// scope(exit) free(table);
	/// assert(insert(Set!int(), table, 1) !is null);
	/// auto slots = occupied(table);
	/// assert(*slots.front == 1);
	/// slots.popFront();
	/// assert(slots.empty);
	/// ---
	bool empty() const @trusted { return index >= fp.pointer.size(table); }

	/// Ditto
	T* front() {
		assert(!empty, "iterator is not empty");
		assert(isOccupied(cast(void*) table, index), "the range rests only on occupied slots");

		return table + index;
	}

	/// Ditto
	void popFront() @trusted {
		assert(!empty, "iterator is not empty");

		// `cast(void*)`: for a struct `T`, `const(T)*` is not implicitly convertible to the helpers' `inout void*`.
		++index;
		while (!empty && !isOccupied(cast(void*) table, index))
			++index;
	}
}


// --- creation, cloning and freeing -------------------------------------------

/// Creates an empty table with at least `config.baseSize` slots (rounded up to a power of two), or returns a null `HashTable!S` on refusal or overflow.
///
/// Params:
///   S = Slot type.
///   config = Initial sizing, neighborhood, and retry parameters.
///
/// Returns: Newly allocated empty `HashTable!S`, or a null handle on refusal or overflow.
///
/// Examples:
/// ---
/// auto table = create!long();
/// scope(exit) free(table);
/// assert(!table.isNull);
/// assert(capacity(table) == 8);
/// ---
HashTable!S create(S)(Config config = Config.init) @trusted {
	mixin fp.pointer.requireAlignable!S;
	assert(config.baseSize > 0, "a table has at least one slot");
	assert(config.neighborhoodSize > 0, "a neighborhood holds at least the home slot");
	assert(config.neighborhoodSize <= maxNeighborhoodSize, "a neighborhood fits the bitmap of maxNeighborhoodSize bits");

	immutable slotCount = fp.dynarray.upperPowerOfTwo(config.baseSize);
	if (slotCount < config.baseSize) return HashTable!S.init;
	if (slotCount > size_t.max / S.sizeof) return HashTable!S.init;
	immutable slotBytes = S.sizeof * slotCount;
	if (slotBytes > size_t.max - (uint.alignof - 1)) return HashTable!S.init;
	immutable bitsOffset = (slotBytes + uint.alignof - 1) & ~size_t(uint.alignof - 1);
	if (slotCount > (size_t.max - bitsOffset) / uint.sizeof) return HashTable!S.init;
	immutable bitsBytes = uint.sizeof * slotCount;

	S* output = cast(S*) fp.pointer.allocateContainer!Header(bitsOffset + bitsBytes, fp.pointer.PointerType.hashTable);
	if (output is null) return HashTable!S.init;

	Header* header = headerOf(output);
	header.base.capacity = slotCount;
	header.base.base.size = slotCount;
	header.config = config;
	header.config.baseSize = slotCount;
	header.slotBits = cast(uint*)(cast(ubyte*) output + bitsOffset);
	core.stdc.string.memset(header.slotBits, 0, bitsBytes);
	fp.lifecycle.emptySlots(output, slotCount);

	assert(valid(HashTable!S(output)), "the new table is a live table");
	assert(validateInvariants(HashTable!S(output)), "create leaves the table valid");
	assert(fp.pointer.size(output) == slotCount, "the table has the rounded slot count");
	assert(occupiedCount(output) == 0, "a new table is empty");
	return HashTable!S(output);
}

/// Ends every occupied slot's lifetime, frees the table and sets `table.ptr` to null.
/// Freeing null or a non-table handle is a no-op.
///
/// Params:
///   S = Slot type.
///   table = Hash table to finalize and release.
///
/// Examples:
/// ---
/// auto table = create!int();
/// free(table);
/// assert(table.isNull);
/// free(table);
/// ---
void free(S)(ref HashTable!S table) @trusted {
	// Neither null nor a non-table can be freed through `headerOf`: the shared dummy, or a header too small for this module's.
	if (!valid(table)) return;
	assert(headerValid(table), "hash table header is valid");

	static if (!fp.lifecycle.isBitMoveable!S) {
		foreach (i; 0 .. fp.pointer.size(table.ptr))
			if (isOccupied(table.ptr, i)) fp.lifecycle.endLifetime(table.ptr[i]);
	}
	release(table.ptr);
	table.ptr = null;
}

/// A new table with the same config and layout as `source` holding a copy of every slot in it, or null if `source` is not a table, the allocator refused, or a slot's copy was refused.
/// Slots are copied through `fp.lifecycle.copyInto` into the positions they hold in `source`; it hashes nothing, so it needs no view.
///
/// Params:
///   S = Slot type.
///   source = Hash table to deep-copy.
///
/// Returns: Newly allocated copy of `source`, or a null handle on refusal or invalid input.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(insert(Set!int(), table, 3) !is null);
/// auto copy = table.clone();
/// scope(exit) copy.free();
/// assert(copy.ptr !is table.ptr);
/// assert(contains(Set!int(), copy, 3));
/// ---
HashTable!S clone(S)(const HashTable!S source) @trusted {
	if (!valid(source)) return HashTable!S.init;
	assert(validateInvariants(source), "clone needs a valid source");

	Config config = headerOf(source.ptr).config;
	config.baseSize = fp.pointer.size(source.ptr);
	auto fresh = create!S(config);
	if (fresh.isNull) return HashTable!S.init;

	foreach (i; 0 .. fp.pointer.size(source.ptr)) {
		if (!isOccupied(source.ptr, i)) continue;
		if (!fp.lifecycle.copyInto(fresh.ptr[i], *cast(S*)(source.ptr + i))) {
			// The slots marked occupied so far are ended with the table.
			free(fresh);
			return HashTable!S.init;
		}
		markOccupied(fresh.ptr, i);
	}
	core.stdc.string.memcpy(headerOf(fresh.ptr).slotBits, headerOf(source.ptr).slotBits, uint.sizeof * fp.pointer.size(source.ptr));

	assert(validateInvariants(fresh), "clone leaves the copy valid");
	assert(occupiedCount(fresh.ptr) == occupiedCount(source.ptr), "the copy holds as many slots as the source");
	return fresh;
}


// --- growth, rehashing and insertion -----------------------------------------

/// Rebuilds the table by moving every slot into a fresh one of the same size, growing if needed; `failures` counts growths already spent against `Config.maxFailRetries`, 0 for a caller outside this module.
/// With `KeyUniqueness.deduplicate`, only the first slot (in slot order) for each equal key is kept and the others are ended.
/// Returns true on success (including for a null table), or false on refusal or placement failure, leaving `table` unchanged.
///
/// Params:
///   S = Slot type matching `View.Slot`.
///   view = View supplying key extraction, hashing, and equality.
///   table = Hash table to rebuild in place.
///   failures = Growth attempts already counted toward `Config.maxFailRetries`; pass 0.
///   uniqueness = Whether to keep duplicate keys or deduplicate them.
///
/// Returns: True if rebuilding succeeded, or false on refusal leaving `table` unchanged.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(insert(Set!int(), table, 1) !is null);
/// assert(insert(Set!int(), table, 2) !is null);
/// foreach (key; table.occupied) *key = 7;
/// assert(rehash(Set!int(), table, 0, KeyUniqueness.deduplicate));
/// assert(contains(Set!int(), table, 7));
/// size_t kept = 0;
/// foreach (key; table.occupied) ++kept;
/// assert(kept == 1);
///
/// HashTable!int nothing;
/// assert(rehash(Set!int(), nothing, 0));
/// ---
bool rehash(View, S)(View view, ref HashTable!S table, size_t failures, KeyUniqueness uniqueness = KeyUniqueness.allowDuplicates) if (isView!View && is(S == View.Slot)) {
	if (!valid(table)) return true;
	assert(validateInvariants(table), "rehash needs a valid table");

	immutable slots = fp.pointer.size(table.ptr);
	immutable rebuilt = rebuild(view, table.ptr, slots, failures, uniqueness) == fp.pointer.notFound;

	assert(validateInvariants(table), "rehash leaves the table valid");
	assert(!rebuilt || validateInvariants(view, table), "a rebuilt table has every key in its home's neighborhood");
	assert(fp.pointer.size(table.ptr) >= slots, "rebuilding never shrinks the table");
	return rebuilt;
}

/// Inserts `slot` without checking whether its key is already present, so a duplicate is stored twice.
/// Returns a pointer to the stored slot (valid until the next insert or `rehash`), or null if the table could not make room.
/// Either way the call takes over `slot`'s lifetime.
/// `table` must come from `create`.
///
/// Params:
///   view = View supplying key extraction, hashing, and equality.
///   table = Hash table to insert into.
///   slot = Slot to store, whose lifetime the call takes over.
///
/// Returns: Pointer to the inserted slot, or null if the table could not make room.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(*insertNew(Set!int(), table, 3) == 3);
/// assert(contains(Set!int(), table, 3));
/// ---
S* insertNew(View, S)(View view, ref HashTable!S table, S slot) if (isView!View && is(S == View.Slot)) {
	assert(valid(table), "insertion needs a table from create");
	assert(headerValid(table), "hash table header is valid");

	immutable hash = hashKey(view, view.keyOf(slot));
	S* stored = placeWithHash(view, table.ptr, slot, hash);

	assert(headerValid(table), "hash table header is valid");
	assert(stored is null || isOccupied(table.ptr, stored - table.ptr), "inserted slot pointer is marked occupied");
	return stored;
}

/// Finds `slot`'s key, inserting `slot` if it is not already present.
/// Returns a pointer to the stored slot (valid until the next insert or `rehash`), or null if the table could not make room.
/// Either way the call takes over `slot`'s lifetime: a slot whose key is already present has its lifetime ended.
/// `table` must come from `create`.
///
/// Params:
///   view = View supplying key extraction, hashing, and equality.
///   table = Hash table to search or insert into.
///   slot = Slot to store if its key is absent, whose lifetime the call takes over.
///
/// Returns: Pointer to the existing or newly inserted slot, or null if growth failed.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// int* first = insert(Set!int(), table, 5);
/// assert(*first == 5);
/// assert(insert(Set!int(), table, 5) is first);
/// ---
S* insert(View, S)(View view, ref HashTable!S table, S slot) if (isView!View && is(S == View.Slot)) {
	assert(valid(table), "insertion needs a table from create");
	assert(headerValid(table), "hash table header is valid");

	immutable hash = hashKey(view, view.keyOf(slot));
	immutable position = locateWithHash(view, table.ptr, view.keyOf(slot), hash);
	if (position != fp.pointer.notFound) {
		assert(isOccupied(table.ptr, position), "slot at position is occupied");
		fp.lifecycle.endLifetime(slot);
		return table.ptr + position;
	}

	S* stored = placeWithHash(view, table.ptr, slot, hash);

	assert(headerValid(table), "hash table header is valid");
	assert(stored is null || isOccupied(table.ptr, stored - table.ptr), "inserted slot pointer is marked occupied");
	assert(stored is null || locate(view, table.ptr, view.keyOf(*stored)) == stored - table.ptr, "the stored slot is found again by its key");
	return stored;
}


// --- lookup ------------------------------------------------------------------

/// The position of the slot whose key equals `key`, or `fp.pointer.notFound`.
/// `key` may be of any type the view's `hash` and `equal` take.
///
/// Params:
///   S = Slot type matching `View.Slot`.
///   view = View supplying key extraction, hashing, and equality.
///   table = Hash table to search.
///   key = Lookup key.
///
/// Returns: Slot position of the matching entry, or `fp.pointer.notFound`.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// int* stored = insert(Set!int(), table, 1);
/// assert(table.ptr + positionOf(Set!int(), table, 1) is stored);
/// assert(positionOf(Set!int(), table, 2) == fp.pointer.notFound);
/// ---
Position positionOf(View, S, K)(View view, const HashTable!S table, auto ref const K key) if (isView!View && is(S == View.Slot)) {
	assert(!valid(table) || headerValid(table), "live hash table has a valid header");

	immutable position = locate(view, table.ptr, key);

	assert(position == fp.pointer.notFound || position < fp.pointer.size(table.ptr), "index or range is within container bounds");
	assert(position == fp.pointer.notFound || isOccupied(table.ptr, position), "found position refers to an occupied slot");
	return position;
}

/// A pointer to the slot whose key equals `key`, valid until the next insert or `rehash`, or null if there is none.
/// Changing the slot through it so that its key hashes differently leaves the table unable to find it until `rehash`, though `removeAtPosition` still removes it.
///
/// Params:
///   S = Slot type matching `View.Slot`.
///   view = View supplying key extraction, hashing, and equality.
///   table = Hash table to search.
///   key = Lookup key.
///
/// Returns: Pointer to the matching slot, or null if absent.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(insert(Set!int(), table, 1) !is null);
/// assert(*find(Set!int(), table, 1) == 1);
/// assert(find(Set!int(), table, 2) is null);
/// ---
inout(S)* find(View, S, K)(View view, inout HashTable!S table, auto ref const K key) if (isView!View && is(S == View.Slot)) {
	assert(!valid(table) || headerValid(table), "live hash table has a valid header");

	immutable position = locate(view, table.ptr, key);

	assert(position == fp.pointer.notFound || isOccupied(table.ptr, position), "found position refers to an occupied slot");
	return position == fp.pointer.notFound ? null : table.ptr + position;
}

/// Whether a slot whose key equals `key` is in the table.
///
/// Params:
///   S = Slot type matching `View.Slot`.
///   view = View supplying key extraction, hashing, and equality.
///   table = Hash table to search.
///   key = Lookup key.
///
/// Returns: True if a slot matching `key` is present.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(!contains(Set!int(), table, 1));
/// assert(insert(Set!int(), table, 1) !is null);
/// assert(contains(Set!int(), table, 1));
/// ---
bool contains(View, S, K)(View view, const HashTable!S table, auto ref const K key) if (isView!View && is(S == View.Slot)) {
	assert(!valid(table) || headerValid(table), "live hash table has a valid header");

	return locate(view, table.ptr, key) != fp.pointer.notFound;
}


// --- removal -----------------------------------------------------------------

/// Ends and removes the slot at `position` of `table`, which must be occupied, clearing its home neighborhood bit and leaving the slot empty.
/// The home is found from the neighborhood bits rather than by hashing, so a slot whose key was changed in place since it was stored is removed correctly.
/// A non-table handle is left alone.
///
/// Params:
///   S = Slot type matching `View.Slot`.
///   view = View the table was filled through; removal needs no hashing, so it only fixes the slot type.
///   table = Hash table to remove the slot from.
///   position = Position of the occupied slot to remove.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(insert(Set!int(), table, 1) !is null);
/// removeAtPosition(Set!int(), table, positionOf(Set!int(), table, 1));
/// assert(!contains(Set!int(), table, 1));
/// ---
void removeAtPosition(View, S)(View view, ref HashTable!S table, Position position) @trusted if (isView!View && is(S == View.Slot)) {
	if (!valid(table)) return;
	assert(headerValid(table), "hash table header is valid");
	assert(position < fp.pointer.size(table.ptr), "index or range is within container bounds");
	assert(isOccupied(table.ptr, position), "slot at position is occupied");

	cast(void) view;
	immutable home = registeredHome(table.ptr, position);
	immutable distance = hashDistance(table.ptr, home, position);
	fp.lifecycle.endLifetime(table.ptr[position]);
	fp.lifecycle.emptySlots(table.ptr + position, 1);
	*slotBitsAt(table.ptr, home) &= ~(uint(1) << distance);
	markVacant(table.ptr, position);

	assert(!isOccupied(table.ptr, position), "slot at position is vacant");
	assert((*slotBitsAt(table.ptr, home) & (uint(1) << distance)) == 0, "the home no longer claims the removed slot");
}

/// Removes and ends the slot whose key equals `key`, if there is one.
///
/// Params:
///   S = Slot type matching `View.Slot`.
///   view = View supplying key extraction, hashing, and equality.
///   table = Hash table to remove the entry from.
///   key = Lookup key.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(insert(Set!int(), table, 1) !is null);
/// remove(Set!int(), table, 1);
/// assert(!contains(Set!int(), table, 1));
/// remove(Set!int(), table, 1); // absent: a no-op
/// ---
void remove(View, S, K)(View view, ref HashTable!S table, auto ref const K key) if (isView!View && is(S == View.Slot)) {
	assert(!valid(table) || headerValid(table), "live hash table has a valid header");

	immutable position = locate(view, table.ptr, key);
	if (position == fp.pointer.notFound) return;

	removeAtPosition(view, table, position);

	assert(!isOccupied(table.ptr, position), "slot at position is vacant");
}


// --- iteration ---------------------------------------------------------------

// wrapper: range constructor for occupied slots
/// Iterates the occupied slots in `table`, yielding `const` pointers for a `const` table and mutable ones otherwise.
///
/// Params:
///   S = Slot type.
///   table = Hash table whose occupied slots are iterated.
///
/// Returns: Input range yielding mutable pointers to each occupied slot.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// foreach (i; 0 .. 3)
/// 	assert(insert(Set!int(), table, i) !is null);
/// int sum = 0;
/// foreach (slot; table.occupied)
/// 	sum += *slot;
/// assert(sum == 3);
/// ---
HashtableIterator!S occupied(S)(HashTable!S table) {
	return occupiedFrom(table.ptr);
}

// wrapper: range constructor for occupied slots
/// Ditto
///
/// Params:
///   S = Slot type.
///   table = Read-only hash table whose occupied slots are iterated.
///
/// Returns: Input range yielding const pointers to each occupied slot.
HashtableIterator!(const S) occupied(S)(const HashTable!S table) {
	return occupiedFrom(table.ptr);
}


// --- queries -----------------------------------------------------------------

// wrapper: the typed-handle form of the pointer check the helpers share
/// Whether `table` holds a live hash table allocation (as opposed to null or another fat pointer kind).
///
/// Params:
///   S = Slot type.
///   table = Hash table handle to check.
///
/// Returns: True if `table` points to a live hash table allocation.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(table.valid);
/// assert(!HashTable!int.init.valid);
/// ---
bool valid(S)(const HashTable!S table) @trusted {
	return isTablePointer(table.ptr);
}

/// The number of slots in `table`, occupied or not.
///
/// Params:
///   S = Slot type.
///   table = Hash table to query.
///
/// Returns: Total slot capacity of `table`, or 0 when not valid.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(table.capacity == 8);
/// ---
size_t capacity(S)(const HashTable!S table) @trusted {
	if (!valid(table)) return 0;

	const Header* header = headerOf(table.ptr);

	assert(header.base.capacity == fp.pointer.size(table.ptr), "a table's capacity is its slot count");
	assert(header.base.capacity > 0, "a live table has at least one slot");
	return header.base.capacity;
}

/// Whether every structural invariant of `table` holds without hashing keys: null, or a valid power-of-two table whose header, inline bitmap pointer, neighborhood bits, and occupied slot count all agree.
///
/// Params:
///   S = Slot type.
///   table = Hash table to validate structurally.
///
/// Returns: True if `table` is null or satisfies all structural invariants.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(table.validateInvariants);
/// assert(HashTable!int.init.validateInvariants);
/// ---
bool validateInvariants(S)(const HashTable!S table) @trusted {
	if (table.ptr is null) return true;
	if (!headerValid(table)) return false;

	immutable slotCount = fp.pointer.size(table.ptr);
	immutable neighborhoodSize = headerOf(table.ptr).config.neighborhoodSize;
	immutable mask = slotCount - 1;
	size_t occupiedSlots = 0;
	size_t homedSlots = 0;
	foreach (position; 0 .. slotCount) {
		immutable bits = *slotBitsAt(table.ptr, position);
		foreach (i; 0 .. maxNeighborhoodSize) {
			if ((bits & (uint(1) << i)) == 0) continue;
			if (i >= neighborhoodSize) return false;
			if (!isOccupied(table.ptr, (position + i) & mask)) return false;
			++homedSlots;
		}
		if (isOccupied(table.ptr, position)) ++occupiedSlots;
	}
	return homedSlots == occupiedSlots;
}

/// Whether every invariant of `table` holds under `view`: all structural invariants plus each occupied slot lies within its home's neighborhood and its home's bit is set.
/// Null holds them as an empty table does.
/// It hashes every slot, so it is for tests and audits, and it fails while a changed key awaits `rehash`.
///
/// Params:
///   S = Slot type matching `View.Slot`.
///   view = View supplying key extraction, hashing, and equality.
///   table = Hash table to validate.
///
/// Returns: True if `table` is null or satisfies all structural and hopscotch invariants.
///
/// Examples:
/// ---
/// auto table = create!int();
/// scope(exit) table.free();
/// assert(insert(Set!int(), table, 3) !is null);
/// assert(validateInvariants(Set!int(), table));
/// ---
bool validateInvariants(View, S)(View view, const HashTable!S table) @trusted if (isView!View && is(S == View.Slot)) {
	if (table.ptr is null) return true;
	if (!validateInvariants(table)) return false;

	immutable neighborhoodSize = headerOf(table.ptr).config.neighborhoodSize;
	foreach (position; 0 .. fp.pointer.size(table.ptr)) {
		if (!isOccupied(table.ptr, position)) continue;
		immutable home = homeOf(table.ptr, hashKey(view, view.keyOf(table.ptr[position])));
		immutable distance = hashDistance(table.ptr, home, position);
		if (distance >= neighborhoodSize) return false;
		if ((*slotBitsAt(table.ptr, home) & (uint(1) << distance)) == 0) return false;
	}
	return true;
}


// --- package helpers ---------------------------------------------------------

/// A hash table's header, in front of the dynarray header its slots have, after the padding that aligns the slots.
package struct Header {
	ubyte[fp.pointer.headerPadding!((uint*).sizeof + Config.sizeof + fp.dynarray.Header.sizeof)] padding; /// Aligns the slots after the header.
	uint* slotBits; /// Inline array parallel to the slots: each slot's neighborhood bitmap, plus `occupiedBit`.
	Config config; /// The configuration the table was created with.
	fp.dynarray.Header base; /// The slots' dynarray header.
}

// wrapper: names the header lookup for a hash table header
/// The header in front of table pointer `pointer`, or a zeroed thread-local dummy for null.
package Header* headerOf(inout void* pointer) {
	return fp.pointer.containerHeaderOf!Header(pointer);
}


// --- helpers -----------------------------------------------------------------

private enum uint occupiedBit = uint(1) << maxNeighborhoodSize;

// How far past its home an insert looks for a free slot to hop back into its neighborhood; beyond it the table grows.
private enum size_t maxProbe = 1024;

private size_t hashKey(View, K)(ref View view, auto ref const K key) {
	static if (__traits(hasMember, View, "hash")) {
		return view.hash(key);
	} else {
		static assert(is(K == View.Key), View.stringof ~ ": a key of another type needs the view's own hash and equal");
		return fp.lifecycle.contentHash(key);
	}
}

private bool keysEqual(View, J, K)(ref View view, auto ref const J stored, auto ref const K key) {
	static if (__traits(hasMember, View, "equal")) {
		return view.equal(stored, key);
	} else {
		static assert(is(K == View.Key), View.stringof ~ ": a key of another type needs the view's own hash and equal");
		return fp.lifecycle.equal(stored, key);
	}
}

private bool isTablePointer(inout void* pointer) @trusted {
	// The tag check reads only the shared 16-byte header: this module's is larger and would overrun a fat pointer that is not a table.
	return fp.pointer.valid(pointer) && fp.pointer.headerOf(pointer).type == fp.pointer.PointerType.hashTable;
}

private bool headerValid(S)(const HashTable!S table) @trusted {
	if (table.ptr is null) return true;
	if (!valid(table)) return false;

	immutable slotCount = fp.pointer.size(table.ptr);
	const Header* header = headerOf(table.ptr);
	if (slotCount == 0 || (slotCount & (slotCount - 1)) != 0) return false;
	if (header.base.capacity != slotCount || header.config.baseSize != slotCount) return false;
	if (header.config.neighborhoodSize == 0 || header.config.neighborhoodSize > maxNeighborhoodSize) return false;
	if (header.slotBits is null || cast(size_t) header.slotBits % uint.alignof != 0) return false;
	return cast(const(ubyte)*) header.slotBits >= cast(const(ubyte)*)(table.ptr + slotCount);
}

private uint* slotBitsAt(inout void* table, Position index) @trusted {
	assert(index < fp.pointer.size(table), "index or range is within container bounds");
	assert(headerOf(table).slotBits !is null, "hash table bitmap pointer is initialized");

	return headerOf(table).slotBits + index;
}

private bool isOccupied(inout void* table, Position index) @trusted {
	return (*slotBitsAt(table, index) & occupiedBit) != 0;
}

private void markOccupied(inout void* table, Position index) @trusted {
	*slotBitsAt(table, index) |= occupiedBit;
}

private void markVacant(inout void* table, Position index) @trusted {
	*slotBitsAt(table, index) &= ~occupiedBit;
}

private Position homeOf(inout void* table, size_t hash) @trusted {
	assert(fp.pointer.size(table) > 0, "a table has at least one slot");
	assert((fp.pointer.size(table) & (fp.pointer.size(table) - 1)) == 0, "a table's slot count is a power of two, so masking wraps");

	return hash & (fp.pointer.size(table) - 1);
}

private size_t hashDistance(inout void* table, Position home, Position position) @trusted {
	assert(home < fp.pointer.size(table), "home slot index is within table bounds");
	assert(position < fp.pointer.size(table), "position is within table bounds");

	immutable slotCount = fp.pointer.size(table);
	immutable distance = position < home ? slotCount - home + position : position - home;

	assert(distance < slotCount, "a distance wraps around the table at most once");
	return distance;
}

// The home whose neighborhood bitmap claims occupied `position`; found from the bits, which a key changed in place leaves correct.
private Position registeredHome(S)(inout S* table, Position position) @trusted {
	assert(isOccupied(table, position), "only an occupied slot has a home");

	immutable slotCount = fp.pointer.size(table);
	immutable neighborhoodSize = headerOf(table).config.neighborhoodSize;
	immutable reach = neighborhoodSize < slotCount ? neighborhoodSize : slotCount;
	foreach (distance; 0 .. reach) {
		immutable home = (position + slotCount - distance) & (slotCount - 1);
		if ((*slotBitsAt(table, home) & (uint(1) << distance)) != 0) return home;
	}
	assert(0, "every occupied slot is claimed by exactly one home within its neighborhood");
}

private size_t occupiedCount(S)(inout S* table) @trusted {
	size_t count = 0;
	foreach (i; 0 .. fp.pointer.size(table))
		count += isOccupied(table, i);

	assert(count <= fp.pointer.size(table), "no more slots are occupied than exist");
	return count;
}

// Frees `table` without ending its slots, for when they have been moved elsewhere.
private void release(S)(S* table) @trusted {
	assert(isTablePointer(table), "hash table pointer is valid");
	assert(headerOf(table).slotBits !is null, "hash table bitmap pointer is initialized");

	cast(void) fp.pointer.allocator(headerOf(table), 0);
}

private HashtableIterator!T occupiedFrom(T)(T* table) {
	HashtableIterator!T slots;
	slots.table = table;
	// A non-table has no slots to probe, so the range is empty rather than reading past a header too small for this module's.
	if (!isTablePointer(cast(void*) table)) {
		slots.index = fp.pointer.size(cast(void*) table);
		return slots;
	}
	if (!slots.empty && !isOccupied(cast(void*) table, 0))
		slots.popFront();

	assert(slots.empty || isOccupied(cast(void*) table, slots.index), "the range starts on an occupied slot");
	return slots;
}

// Moves the latest-homed slot within reach before `vacancy` into it, returning the slot it vacated, or `fp.pointer.notFound`.
private Position hopInto(View, S)(ref View view, S* table, Position vacancy) @trusted {
	assert(vacancy < fp.pointer.size(table), "the vacancy is within the table");
	assert(!isOccupied(table, vacancy), "candidate free slot is vacant");

	immutable neighborhoodSize = headerOf(table).config.neighborhoodSize;
	immutable slotCount = fp.pointer.size(table);
	immutable mask = slotCount - 1;
	foreach_reverse (back; 1 .. neighborhoodSize) {
		immutable home = (vacancy + slotCount - back) & mask;
		immutable bits = *slotBitsAt(table, home);
		immutable uint nearer = bits & ((uint(1) << back) - 1);
		if (nearer == 0) continue;

		immutable offset = core.bitop.bsf(nearer);
		immutable from = (home + offset) & mask;
		assert(isOccupied(table, from), "a set neighborhood bit names an occupied slot");

		static if (fp.lifecycle.isBitMoveable!S)
			core.stdc.string.memcpy(table + vacancy, table + from, S.sizeof);
		else
			fp.lifecycle.moveInto(table[vacancy], table[from]);

		*slotBitsAt(table, home) = (bits & ~(uint(1) << offset)) | (uint(1) << back);
		markOccupied(table, vacancy);
		markVacant(table, from);

		assert(isOccupied(table, vacancy), "the moved slot occupies the vacancy");
		assert(!isOccupied(table, from), "source slot was vacated after move");
		assert((*slotBitsAt(table, home) & (uint(1) << back)) != 0, "the home claims the slot at its new distance");
		assert((*slotBitsAt(table, home) & (uint(1) << offset)) == 0, "the home no longer claims the old distance");
		return from;
	}
	return fp.pointer.notFound;
}

// A free slot in `home`'s neighborhood, or `fp.pointer.notFound`.
// A farther one is hopped back, hopscotch-style, by moving slots that stay near home into it.
private Position findEmptyHashPosition(View, S)(ref View view, S* table, Position home) @trusted {
	assert(home < fp.pointer.size(table), "home slot index is within table bounds");
	assert(headerOf(table).config.neighborhoodSize > 0, "a neighborhood holds at least the home slot");
	assert(headerOf(table).config.neighborhoodSize <= maxNeighborhoodSize, "the stored neighborhood fits the bitmap of maxNeighborhoodSize bits");

	immutable neighborhoodSize = headerOf(table).config.neighborhoodSize;
	immutable slotCount = fp.pointer.size(table);
	immutable mask = slotCount - 1;
	immutable reach = neighborhoodSize < slotCount ? neighborhoodSize : slotCount;
	foreach (i; 0 .. reach) {
		immutable probe = (home + i) & mask;
		if (!isOccupied(table, probe)) return probe;
	}
	if (neighborhoodSize >= slotCount) return fp.pointer.notFound;

	Position vacancy = fp.pointer.notFound;
	immutable limit = slotCount < maxProbe ? slotCount : maxProbe;
	foreach (i; reach .. limit) {
		immutable probe = (home + i) & mask;
		if (isOccupied(table, probe)) continue;
		vacancy = probe;
		break;
	}
	if (vacancy == fp.pointer.notFound) return fp.pointer.notFound;

	while (hashDistance(table, home, vacancy) >= neighborhoodSize) {
		immutable from = hopInto(view, table, vacancy);
		if (from == fp.pointer.notFound) return fp.pointer.notFound;
		assert(!isOccupied(table, from), "source slot was vacated after move");
		assert(hashDistance(table, home, from) < hashDistance(table, home, vacancy), "each hop brings the vacancy nearer home");
		vacancy = from;
	}

	assert(!isOccupied(table, vacancy), "candidate free slot is vacant");
	assert(hashDistance(table, home, vacancy) < neighborhoodSize, "the vacancy lies within home's neighborhood");
	return vacancy;
}

// bounded: the table's `maxFailRetries`, which `failures` counts towards, through `rebuild`
// Claims a slot near `hash`'s home, growing `table` if needed, and returns its position.
// `fp.pointer.notFound` on refusal or exhausted retries, `table` unchanged.
private Position claim(View, S)(ref View view, ref S* table, size_t hash, size_t failures) @trusted {
	assert(isTablePointer(table), "hash table pointer is valid");
	assert(failures <= headerOf(table).config.maxFailRetries, "failures never pass the retry limit");

	immutable home = homeOf(table, hash);
	immutable position = findEmptyHashPosition(view, table, home);
	if (position == fp.pointer.notFound) {
		if (failures >= headerOf(table).config.maxFailRetries) return fp.pointer.notFound;
		immutable currentSize = fp.pointer.size(table);
		if (currentSize > size_t.max / 2) return fp.pointer.notFound;
		if (rebuild(view, table, 2 * currentSize, failures + 1) != fp.pointer.notFound)
			return fp.pointer.notFound;
		return claim(view, table, hash, failures + 1);
	}

	*slotBitsAt(table, home) |= (uint(1) << hashDistance(table, home, position));
	markOccupied(table, position);

	assert(isOccupied(table, position), "slot at position is occupied");
	assert(hashDistance(table, home, position) < headerOf(table).config.neighborhoodSize, "the claimed slot lies within home's neighborhood");
	assert((*slotBitsAt(table, home) & (uint(1) << hashDistance(table, home, position))) != 0, "the home claims the slot");
	return position;
}

// A rebuild's result: `status` is `fp.pointer.notFound` on success, else an unplaceable slot or `fp.pointer.allocationRefused`.
// The caller frees `dropped`.
private struct Rebuilt(S) {
	size_t status;
	S* fresh;
	fp.dynarray.DynamicArray!size_t dropped;
}

// bounded: the table's `maxFailRetries`, which `failures` counts towards, through `claim`
// Copies the occupied slots' bytes into a fresh table; on failure the fresh table is released and `table` is untouched.
private Rebuilt!S rebuildBitMoveable(View, S)(ref View view, S* table, Config config, size_t failures, KeyUniqueness uniqueness) @trusted {
	Rebuilt!S result;
	result.fresh = create!S(config).ptr;
	if (result.fresh is null) {
		result.status = fp.pointer.allocationRefused;
		return result;
	}

	result.status = fp.pointer.notFound;
	foreach (i; 0 .. fp.pointer.size(table)) {
		if (!isOccupied(table, i)) continue;
		immutable hash = hashKey(view, view.keyOf(table[i]));
		immutable duplicate = uniqueness == KeyUniqueness.deduplicate && locateWithHash(view, result.fresh, view.keyOf(table[i]), hash) != fp.pointer.notFound;
		if (duplicate) {
			if (fp.dynarray.pushBack(result.dropped, i)) continue;
			result.status = fp.pointer.allocationRefused;
		} else {
			immutable position = claim(view, result.fresh, hash, failures);
			if (position != fp.pointer.notFound) {
				core.stdc.string.memcpy(result.fresh + position, table + i, S.sizeof);
				continue;
			}
			result.status = i;
		}
		release(result.fresh);
		result.fresh = null;
		return result;
	}
	return result;
}

// bounded: the table's `maxFailRetries`, which `failures` counts towards, through `claim`
// Places slot indices first and moves the slots only once the layout succeeded, so a failure leaves `table` untouched.
private Rebuilt!S rebuildManaged(View, S)(ref View view, S* table, Config config, size_t failures, KeyUniqueness uniqueness) @trusted {
	static struct IndexedView {
		alias Slot = size_t;
		alias Key = View.Key;
		View* inner;
		S* source;
		// wrapper: these three forward the isView protocol from a slot's index to `inner`
		auto keyOf(ref const size_t index) const @nogc nothrow { return inner.keyOf(source[index]); }
		size_t hash(K)(auto ref const K key) const @nogc nothrow { return hashKey(*inner, key); }
		bool equal(J, K)(auto ref const J first, auto ref const K second) const @nogc nothrow { return keysEqual(*inner, first, second); }
	}

	Rebuilt!S result;
	auto indexedView = IndexedView(&view, table);
	size_t* indices = create!size_t(config).ptr;
	if (indices is null) {
		result.status = fp.pointer.allocationRefused;
		return result;
	}
	scope(exit) release(indices);

	foreach (i; 0 .. fp.pointer.size(table)) {
		if (!isOccupied(table, i)) continue;
		immutable hash = hashKey(view, view.keyOf(table[i]));
		immutable duplicate = uniqueness == KeyUniqueness.deduplicate && locateWithHash(indexedView, indices, view.keyOf(table[i]), hash) != fp.pointer.notFound;
		if (duplicate) {
			if (fp.dynarray.pushBack(result.dropped, i)) continue;
			result.status = fp.pointer.allocationRefused;
			return result;
		}
		immutable position = claim(indexedView, indices, hash, failures);
		if (position == fp.pointer.notFound) {
			result.status = i;
			return result;
		}
		indices[position] = i;
	}

	Config finalConfig = headerOf(indices).config;
	finalConfig.baseSize = fp.pointer.size(indices);
	result.fresh = create!S(finalConfig).ptr;
	if (result.fresh is null) {
		result.status = fp.pointer.allocationRefused;
		return result;
	}

	immutable finalSize = fp.pointer.size(indices);
	core.stdc.string.memcpy(headerOf(result.fresh).slotBits, headerOf(indices).slotBits, uint.sizeof * finalSize);
	foreach (position; 0 .. finalSize)
		if (isOccupied(indices, position)) fp.lifecycle.moveInto(result.fresh[position], table[indices[position]]);
	foreach (i; fp.dynarray.slice(result.dropped))
		fp.lifecycle.endLifetime(table[i]);
	result.status = fp.pointer.notFound;
	return result;
}

// bounded: the table's `maxFailRetries`, which `failures` counts towards, through `claim`
// Rebuilds `table` at `newSize` slots: `fp.pointer.notFound` on success, else an unplaceable slot or `fp.pointer.allocationRefused`, `table` unchanged.
private size_t rebuild(View, S)(ref View view, ref S* table, size_t newSize, size_t failures, KeyUniqueness uniqueness = KeyUniqueness.allowDuplicates) @trusted {
	assert(isTablePointer(table), "hash table pointer is valid");
	assert(newSize >= occupiedCount(table), "the new table must hold every occupied slot");

	Config config = headerOf(table).config;
	config.baseSize = newSize;
	static if (fp.lifecycle.isBitMoveable!S) {
		auto rebuilt = rebuildBitMoveable(view, table, config, failures, uniqueness);
	} else {
		auto rebuilt = rebuildManaged(view, table, config, failures, uniqueness);
	}
	scope(exit) fp.dynarray.free(rebuilt.dropped);
	if (rebuilt.status != fp.pointer.notFound) return rebuilt.status;

	immutable slots = occupiedCount(table);
	release(table);
	table = rebuilt.fresh;

	assert(validateInvariants(view, HashTable!S(table)), "a rebuilt table has every key in its home's neighborhood");
	assert(occupiedCount(table) == slots - fp.dynarray.size(rebuilt.dropped), "only deduplicated slots were left behind");
	return fp.pointer.notFound;
}

// Stores `slot` in a claimed slot and returns it, or null if none could be claimed; `slot`'s lifetime is taken over either way.
private S* placeWithHash(View, S)(ref View view, ref S* table, ref S slot, size_t hash) @trusted {
	assert(isTablePointer(table), "hash table pointer is valid");

	immutable position = claim(view, table, hash, 0);
	if (position == fp.pointer.notFound) {
		fp.lifecycle.endLifetime(slot);
		return null;
	}

	static if (fp.lifecycle.isBitMoveable!S)
		core.stdc.string.memcpy(table + position, &slot, S.sizeof);
	else
		fp.lifecycle.moveInto(table[position], slot);
	return table + position;
}

// The position of the slot in `hash`'s home neighborhood whose key equals `key`, or `fp.pointer.notFound`.
private Position locateWithHash(View, S, K)(ref View view, inout S* table, auto ref const K key, size_t hash) @trusted {
	if (!isTablePointer(table)) return fp.pointer.notFound;
	assert(headerOf(table).config.neighborhoodSize <= maxNeighborhoodSize, "the stored neighborhood fits the bitmap of maxNeighborhoodSize bits");

	immutable mask = fp.pointer.size(table) - 1;
	immutable home = homeOf(table, hash);
	uint bits = *slotBitsAt(table, home) & ~occupiedBit;
	while (bits != 0) {
		immutable offset = core.bitop.bsf(bits);
		bits &= bits - 1;
		immutable probe = (home + offset) & mask;
		assert(isOccupied(table, probe), "a set neighborhood bit names an occupied slot");
		if (keysEqual(view, view.keyOf(table[probe]), key)) return probe;
	}
	return fp.pointer.notFound;
}

// The position of the slot whose key equals `key`, or `fp.pointer.notFound`.
private Position locate(View, S, K)(ref View view, inout S* table, auto ref const K key) @trusted {
	// Null has no slots, so `homeOf` would mask zero; a non-table's header is too small for this module's to read.
	if (!isTablePointer(table)) return fp.pointer.notFound;
	return locateWithHash(view, table, key, hashKey(view, key));
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	private __gshared int finalizeCallCount = 0;

	// Hashes each key to its own value, so a test can name every key's home.
	private struct Identity {
		alias Slot = int;
		alias Key = int;
		ref const(int) keyOf(return ref const int slot) const @nogc nothrow { return slot; }
		size_t hash(int key) const @nogc nothrow { return cast(size_t) key; }
	}

	// Two homes whatever the table size, so growing never relieves collisions.
	private struct Parity {
		alias Slot = int;
		alias Key = int;
		ref const(int) keyOf(return ref const int slot) const @nogc nothrow { return slot; }
		size_t hash(int key) const @nogc nothrow { return cast(size_t) key & 1; }
	}

	// `Identity` until `collapseHashes` is set, then sends every key home to slot 0.
	private __gshared bool collapseHashes;
	private struct Collapsible {
		alias Slot = int;
		alias Key = int;
		ref const(int) keyOf(return ref const int slot) const @nogc nothrow { return slot; }
		size_t hash(int key) const @nogc nothrow { return collapseHashes ? 0 : cast(size_t) key; }
	}

	// A key whose lifetime is counted: each live one ended bumps `finalizeCallCount`.
	private struct Tracked {
		int value;
		bool live;

		void finalize() @nogc nothrow {
			if (live) ++finalizeCallCount;
			live = false;
		}

		static bool equal(ref const Tracked first, ref const Tracked second) @nogc nothrow { return first.value == second.value; }
		static size_t contentHash(ref const Tracked tracked) @nogc nothrow { return cast(size_t) tracked.value; }
	}

	// A handle view: slots index `names`, which the test may rewrite to change a key in the caller's storage.
	private struct Names {
		alias Slot = uint;
		alias Key = const(char)[];
		fp.dynarray.DynamicArray!(const(char)[]) names;

		const(char)[] keyOf(ref const uint i) const @nogc nothrow {
			assert(i < fp.dynarray.size(names), "index or range is within container bounds");

			return names[i];
		}

		size_t hash(const(char)[] key) const @nogc nothrow @trusted { return cast(size_t) fp.algorithms.hashBytes(cast(const(ubyte)[]) key); }
		bool equal(const(char)[] first, const(char)[] second) const @nogc nothrow { return first == second; }
	}

	private size_t countOccupied(S)(HashTable!S table) {
		size_t count = 0;
		foreach (slot; occupied(table))
			++count;
		return count;
	}
}

@system unittest {
	HashTable!int neverCreated;
	assert(!valid(neverCreated), "a null handle is not a live table");
	assert(capacity(neverCreated) == 0, "a null handle has no slots");
	assert(!contains(Set!int(), neverCreated, 1), "a null table contains nothing");
	assert(find(Set!int(), neverCreated, 1) is null, "a null table finds nothing");
	remove(Set!int(), neverCreated, 1);
	free(neverCreated);
	assert(neverCreated.isNull, "freeing a null table leaves it null");

	// Another kind of fat pointer is not a table, and finding that out reads only the shared 16-byte header.
	auto dynarrayHandle = fp.dynarray.create!int(4);
	assert(!dynarrayHandle.isNull, "creating a small array succeeds");
	auto foreignArray = HashTable!int(dynarrayHandle.ptr);
	assert(!valid(foreignArray), "a dynarray is not a table");
	assert(capacity(foreignArray) == 0, "a dynarray has no table slots");
	assert(find(Set!int(), foreignArray, 1) is null, "a dynarray finds nothing as a table");
	assert(positionOf(Set!int(), foreignArray, 1) == fp.pointer.notFound, "a dynarray has no table positions");
	assert(!contains(Set!int(), foreignArray, 1), "a dynarray contains nothing as a table");
	remove(Set!int(), foreignArray, 1);
	removeAtPosition(Set!int(), foreignArray, 0);
	assert(occupied(foreignArray).empty, "a dynarray has no occupied table slots");
	assert(clone(foreignArray).isNull, "a dynarray is not cloned as a table");
	free(foreignArray);
	assert(!foreignArray.isNull, "freeing a non-table leaves the handle alone");
	assert(fp.dynarray.valid(dynarrayHandle), "freeing a non-table leaves its allocation alone");
	fp.dynarray.free(dynarrayHandle);

	int* heapHandle = fp.pointer.allocate!int(4);
	auto foreignHeap = HashTable!int(heapHandle);
	assert(!valid(foreignHeap), "a heap pointer is not a table");
	assert(capacity(foreignHeap) == 0, "a heap pointer has no table slots");
	assert(find(Set!int(), foreignHeap, 1) is null, "a heap pointer finds nothing as a table");
	assert(!contains(Set!int(), foreignHeap, 1), "a heap pointer contains nothing as a table");
	removeAtPosition(Set!int(), foreignHeap, 0);
	free(foreignHeap);
	assert(!foreignHeap.isNull, "freeing a non-table leaves the handle alone");
	assert(fp.pointer.valid(heapHandle), "freeing a non-table leaves its allocation alone");
	fp.pointer.free(heapHandle);

	auto table = create!int();
	scope(exit) assert(table.isNull, "free nulled the handle");
	scope(exit) free(table);
	assert(!table.isNull, "creating a table succeeds");
	assert(valid(table), "a created table is live");

	int* five = insertNew(Set!int(), table, 5);
	assert(*five == 5, "insertNew stores the slot");
	immutable fivePosition = positionOf(Set!int(), table, 5);
	assert(fivePosition == fp.lifecycle.contentHash(5) % fp.pointer.size(table.ptr), "an uncontested key sits at its home");
	assert(table[fivePosition] == 5, "indexing a position reads its slot");
	assert(find(Set!int(), table, 5) is five, "find returns the stored slot");
	assert(insert(Set!int(), table, 5) is five, "inserting a present key returns the existing slot");
	static assert(is(typeof(find(Set!int(), cast(const) table, 5)) == const(int)*), "finding in a const table yields a const pointer");

	int* six = insert(Set!int(), table, 6);
	assert(six !is five, "a new key gets its own slot");
	assert(*six == 6, "insert stores the slot");

	auto set = Set!int();
	assert(rebuild(set, table.ptr, 2 * capacity(table), 0) == fp.pointer.notFound, "rebuilding at twice the size succeeds");
	assert(capacity(table) == 16, "the rebuilt table has the new size");
	assert(*find(Set!int(), table, 5) == 5, "keys survive a rebuild");
	assert(*find(Set!int(), table, 6) == 6, "keys survive a rebuild");
	assert(find(Set!int(), table, 7) is null, "a rebuild adds no keys");

	remove(Set!int(), table, 5);
	assert(find(Set!int(), table, 5) is null, "a removed key is not found");

	// Removing clears the key's neighborhood bit, so lookups in its home slot stop probing the empty slot.
	auto homes = create!int();
	assert(!homes.isNull, "creating a table succeeds");
	scope(exit) free(homes);
	assert(insert(Identity(), homes, 3) !is null, "inserting into a small table succeeds");
	assert(insert(Identity(), homes, 11) !is null, "inserting into a small table succeeds");
	assert(insert(Identity(), homes, 4) !is null, "inserting into a small table succeeds");
	assert(*slotBitsAt(homes.ptr, 3) == (occupiedBit | 0b11), "home 3 claims 3 at distance 0 and 11 at distance 1");
	remove(Identity(), homes, 11);
	assert(*slotBitsAt(homes.ptr, 3) == (occupiedBit | 0b1), "removing 11 cleared its bit in home 3");
	assert(*slotBitsAt(homes.ptr, 4) == 0b10, "home 4 claims 4 at distance 1, and slot 4 is now vacant");
	assert(isOccupied(homes.ptr, 5), "4 sits in slot 5");
	remove(Identity(), homes, 4);
	assert(*slotBitsAt(homes.ptr, 4) == 0, "removing 4 cleared its home's bits");
	assert(!isOccupied(homes.ptr, 5), "removing 4 vacated slot 5");
	remove(Identity(), homes, 3);
	foreach (i; 0 .. capacity(homes))
		assert(*slotBitsAt(homes.ptr, i) == 0, "an emptied table has no bits set");

	static struct Wide { align(fp.pointer.maxAlignment) int key; }
	auto wides = create!Wide();
	assert(!wides.isNull, "creating a table succeeds");
	scope(exit) free(wides);
	assert(cast(size_t) wides.ptr % Wide.alignof == 0, "over-aligned slots are aligned");
	assert(insert(Set!Wide(), wides, Wide(1)) !is null, "inserting an over-aligned slot succeeds");

	// Struct padding is garbage, so two keys with the same fields must still be the same key.
	static struct Padded { align(fp.pointer.maxAlignment) char pad; int key; }
	auto padded = create!Padded();
	assert(!padded.isNull, "creating a table succeeds");
	scope(exit) free(padded);
	Padded first, second;
	core.stdc.string.memset(cast(ubyte*)&first, 0xAA, Padded.sizeof);
	core.stdc.string.memset(cast(ubyte*)&second, 0xBB, Padded.sizeof);
	first.pad = 1;
	second.pad = 1;
	first.key = 2;
	second.key = 2;
	const Padded* stored = insert(Set!Padded(), padded, first);
	assert(stored !is null, "inserting a padded key succeeds");
	assert(insert(Set!Padded(), padded, second) is stored, "a key differing only in padding is the same key");
	assert(find(Set!Padded(), padded, second) is stored, "padding does not affect lookups");
	assert(contains(Set!Padded(), padded, second), "padding does not affect membership");
	remove(Set!Padded(), padded, second);
	assert(!contains(Set!Padded(), padded, first), "removing through one padding removes the key");
}

@system unittest {
	// Cloning copies slots rather than moving them, so the source keeps every one of its own.
	static struct DeepKey {
		int* data;
		int id;

		void finalize() @nogc nothrow {
			if (data !is null) ++finalizeCallCount;
			data = null;
		}

		void copyTo(ref DeepKey destination) @nogc nothrow {
			destination.id = id;
			destination.data = cast(int*) 1;
		}

		static bool equal(ref const DeepKey first, ref const DeepKey second) @nogc nothrow { return first.id == second.id; }
		static size_t contentHash(ref const DeepKey key) @nogc nothrow { return cast(size_t) key.id; }
	}
	Config config;
	config.neighborhoodSize = 2;
	auto source = create!DeepKey(config);
	assert(!source.isNull, "creating a table succeeds");
	foreach (id; 0 .. 6)
		assert(insert(Set!DeepKey(), source, DeepKey(cast(int*) 2, id)) !is null, "inserting into a small table succeeds");
	finalizeCallCount = 0;
	auto twin = clone(source);
	assert(!twin.isNull, "cloning a small table succeeds");
	assert(twin.ptr !is source.ptr, "a clone has its own allocation");
	assert(finalizeCallCount == 0, "cloning ends nothing");
	assert(capacity(twin) == capacity(source), "a clone has the source's size");
	assert(headerOf(twin.ptr).config.neighborhoodSize == 2, "a clone has the source's config");
	assert(validateInvariants(Set!DeepKey(), twin), "a clone's keys sit in their homes' neighborhoods");
	size_t twinKeys = 0;
	foreach (key; occupied(twin)) {
		++twinKeys;
		assert(key.data == cast(int*) 1, "every slot was copied through copyTo");
		assert(contains(Set!DeepKey(), twin, *key), "every copied key is found");
	}
	assert(twinKeys == 6, "every slot was copied");
	free(twin);
	assert(finalizeCallCount == 6, "freeing the clone ended its copies");
	foreach (key; occupied(source))
		assert(key.data == cast(int*) 2, "the source keeps its own slots");
	free(source);
	assert(finalizeCallCount == 12, "freeing the source ended its slots");
	assert(source.isNull, "free nulled the handle");

	// A clone whose slot copy is refused frees the fresh table, ending the slots already copied into it.
	static struct CopyAllocating {
		int* data;
		int id;

		void finalize() @nogc nothrow {
			if (data !is null) {
				fp.pointer.free(data);
				++finalizeCallCount;
			}
			data = null;
		}

		bool copyTo(ref CopyAllocating destination) @nogc nothrow {
			destination.id = id;
			destination.data = fp.pointer.allocate!int(1);
			return destination.data !is null;
		}

		static bool equal(ref const CopyAllocating first, ref const CopyAllocating second) @nogc nothrow { return first.id == second.id; }
		static size_t contentHash(ref const CopyAllocating key) @nogc nothrow { return cast(size_t) key.id; }
	}
	auto copySource = create!CopyAllocating();
	assert(!copySource.isNull, "creating a table succeeds");
	foreach (id; [1, 2, 3])
		assert(insert(Set!CopyAllocating(), copySource, CopyAllocating(null, id)) !is null, "inserting into a small table succeeds");
	finalizeCallCount = 0;
	const freshPlusTwoCopies = fp.testing.limitAllocations(3);
	assert(clone(copySource).isNull, "a clone whose third copy is refused fails");
	fp.testing.restoreAllocator(freshPlusTwoCopies);
	assert(finalizeCallCount == 2, "the two copies made before the refusal were ended");
	const noTable = fp.testing.limitAllocations(0);
	assert(clone(copySource).isNull, "a clone whose table is refused fails");
	fp.testing.restoreAllocator(noTable);
	free(copySource);
	assert(finalizeCallCount == 2, "the source's slots own nothing to end");
	assert(copySource.isNull, "free nulled the handle");

	// A table cannot be copied onto itself or onto another handle to the same allocation.
	static if (fp.testing.catchesAborts) {
		auto original = create!int();
		scope(exit) free(original);
		HashTable!int alias_ = original;
		assert(fp.testing.aborts(() { cast(void) original.copyTo(alias_); }), "copying onto a handle sharing the allocation is rejected");
		assert(fp.testing.aborts(() { cast(void) original.copyTo(original); }), "copying a table onto itself is rejected");
	}
}

@system unittest {
	// With the default config the neighborhood spans the whole table, so a ninth key must grow it.
	auto table = create!int();
	assert(!table.isNull, "creating a table succeeds");
	scope(exit) free(table);
	foreach (i; 0 .. 8)
		assert(insert(Set!int(), table, i) !is null, "inserting into a small table succeeds");
	assert(capacity(table) == 8, "eight keys fit the default table");

	auto previous = fp.testing.limitAllocations();
	assert(insert(Set!int(), table, 100) is null, "a ninth key needs growth, which is refused");
	assert(!rehash(Set!int(), table, 0), "a rehash needs a fresh table, which is refused");
	fp.testing.restoreAllocator(previous);
	assert(capacity(table) == 8, "refusals leave the table's size alone");
	assert(!contains(Set!int(), table, 100), "a refused insert stores nothing");
	foreach (i; 0 .. 8)
		assert(contains(Set!int(), table, i), "refusals leave every key in place");

	assert(rehash(Set!int(), table, 0), "rehashing with allocation allowed succeeds");
	foreach (i; 0 .. 8)
		assert(contains(Set!int(), table, i), "a rehash keeps every key");

	// A null table is not a table, so rehashing it is a no-op rather than an assertion.
	HashTable!int nothing;
	assert(rehash(Set!int(), nothing, 0), "rehashing a null table succeeds");
	assert(nothing.isNull, "rehashing a null table leaves it null");

	assert(*insert(Set!int(), table, 100) == 100, "a ninth key grows the table");
	assert(capacity(table) > 8, "the table grew");
	foreach (i; 0 .. 8)
		assert(*find(Set!int(), table, i) == i, "growth keeps every key");

	// A refused table allocation returns null.
	previous = fp.testing.limitAllocations(0);
	assert(create!int().isNull, "creating is refused with no allocation allowed");
	fp.testing.restoreAllocator(previous);

	// A slot count whose byte count wraps is refused before the allocator sees a wrapped, too-small request.
	static size_t requests;
	static fp.pointer.Allocator underlying;
	static void* counting(void* pointer, size_t size) {
		if (size > 0) ++requests;
		return underlying(pointer, size);
	}
	requests = 0;
	underlying = fp.pointer.allocator;
	fp.pointer.allocator = &counting;
	scope(exit) fp.pointer.allocator = underlying;
	Config huge;
	huge.baseSize = size_t.max / 4 + 2;
	assert(create!int(huge).isNull, "a slot count whose bytes wrap is refused");
	assert(requests == 0, "the wrapped request never reached the allocator");
	// The slots and the inline bitmaps come in one allocation.
	auto counted = create!int();
	scope(exit) free(counted);
	assert(!counted.isNull, "creating a table succeeds");
	assert(requests == 1, "a table is one allocation");
}

@system unittest {
	// 15 wrapped to slot 0 from home 7, so slot-order reinsertion puts it at 7; 7 takes slot 0 by hopping 0 to slot 1.
	Config config;
	config.neighborhoodSize = 2;
	config.maxFailRetries = 0;
	auto wrapped = create!int(config);
	assert(!wrapped.isNull, "creating a table succeeds");
	scope(exit) free(wrapped);
	foreach (key; [7, 15, 0])
		assert(insert(Identity(), wrapped, key) !is null, "inserting within the neighborhoods succeeds");

	assert(rehash(Identity(), wrapped, 0), "the keys fit a rehash at the same size");
	assert(capacity(wrapped) == 8, "a rehash keeps the size when the keys fit");
	assert(wrapped[0] == 7, "7 hopped 0 aside to take slot 0");
	assert(wrapped[1] == 0, "0 was hopped to slot 1");
	assert(wrapped[7] == 15, "15 was reinserted at its home");
	foreach (key; [7, 15, 0])
		assert(contains(Identity(), wrapped, key), "every key survives the rehash");

	// Only two home slots whatever the table size, so growing never relieves the collisions and inserts genuinely fail.
	config.neighborhoodSize = 4;
	config.maxFailRetries = 1;
	auto crowded = create!int(config);
	assert(!crowded.isNull, "creating a table succeeds");
	scope(exit) free(crowded);
	foreach (key; [0, 2, 4, 6, 1])
		assert(insert(Parity(), crowded, key) !is null, "inserting within the neighborhoods succeeds");
	assert(insert(Parity(), crowded, 3) is null, "a key whose home stays full fails after its retries");
	foreach (key; [0, 2, 4, 6, 1])
		assert(contains(Parity(), crowded, key), "a failed insert keeps every key");

	// A key the fresh table cannot place fails the rehash with its slot, and the table keeps its keys where they were.
	config.neighborhoodSize = 1;
	config.maxFailRetries = 0;
	auto homed = create!int(config);
	assert(!homed.isNull, "creating a table succeeds");
	scope(exit) free(homed);
	foreach (key; [0, 1, 2])
		assert(insert(Collapsible(), homed, key) !is null, "inserting at distinct homes succeeds");
	collapseHashes = true;
	immutable stuck = rehash(Collapsible(), homed, 0);
	collapseHashes = false;
	assert(!stuck, "keys collapsed onto one home cannot be placed");
	assert(homed[0] == 0, "a failed rehash leaves each key where it was");
	assert(homed[1] == 1, "a failed rehash leaves each key where it was");
	assert(homed[2] == 2, "a failed rehash leaves each key where it was");
	foreach (key; [0, 1, 2])
		assert(contains(Collapsible(), homed, key), "a failed rehash keeps every key findable");
}

@system unittest {
	// Removing or freeing ends each stored key exactly once; growing moves keys without ending them.
	auto table = create!Tracked();
	assert(!table.isNull, "creating a table succeeds");
	assert(occupied(table).empty, "a new table has no occupied slots");
	finalizeCallCount = 0;
	foreach (i; 0 .. 9)
		assert(insert(Set!Tracked(), table, Tracked(i, true)) !is null, "inserting into a small table succeeds");
	assert(capacity(table) > 8, "nine keys grew the table");
	assert(finalizeCallCount == 0, "growing moves keys without ending them");

	remove(Set!Tracked(), table, Tracked(2));
	assert(finalizeCallCount == 1, "removing ended the key");
	assert(!contains(Set!Tracked(), table, Tracked(2)), "a removed key is gone");
	remove(Set!Tracked(), table, Tracked(99));
	assert(finalizeCallCount == 1, "removing an absent key ends nothing");

	bool[9] seen;
	size_t count = 0;
	foreach (tracked; occupied(table)) {
		seen[tracked.value] = true;
		count++;
	}
	assert(count == 8, "iteration visits every remaining key");
	assert(!seen[2], "iteration skips the removed key");

	// A key the table does not keep, because it is already there, has its lifetime ended by the call.
	assert(insert(Set!Tracked(), table, Tracked(3, true)).value == 3, "inserting a present key returns the stored one");
	assert(finalizeCallCount == 2, "the duplicate key passed in was ended");
	free(table);
	assert(finalizeCallCount == 10, "freeing ended the eight stored keys");
	assert(table.isNull, "free nulled the handle");

	// ... and so does one there is no room for.
	Config tiny;
	tiny.baseSize = 1;
	auto tight = create!Tracked(tiny);
	assert(!tight.isNull, "creating a table succeeds");
	finalizeCallCount = 0;
	assert(insert(Set!Tracked(), tight, Tracked(1, true)) !is null, "the first key fits a one-slot table");
	const rationed = fp.testing.limitAllocations(0);
	assert(insert(Set!Tracked(), tight, Tracked(2, true)) is null, "a second key needs growth, which is refused");
	assert(finalizeCallCount == 1, "the refused key was ended");
	assert(insertNew(Set!Tracked(), tight, Tracked(3, true)) is null, "insertNew is refused the same way");
	assert(finalizeCallCount == 2, "the refused key was ended");
	fp.testing.restoreAllocator(rationed);
	free(tight);
	assert(finalizeCallCount == 3, "freeing ended the stored key");

	// Lookups take the key by reference: only `insert`'s by-value slot is a copy, and it is moved into the table.
	static size_t copyCount;
	static struct CopiedKey {
		int* data;

		this(this) @nogc nothrow { ++copyCount; }

		void finalize() @nogc nothrow {
			if (data !is null) ++finalizeCallCount;
			data = null;
		}

		static bool equal(ref const CopiedKey first, ref const CopiedKey second) @nogc nothrow { return first.data is second.data; }
		static size_t contentHash(ref const CopiedKey key) @nogc nothrow { return cast(size_t) key.data; }
	}
	auto copied = create!CopiedKey();
	assert(!copied.isNull, "creating a table succeeds");
	CopiedKey key = CopiedKey(cast(int*) 1);
	copyCount = 0;
	finalizeCallCount = 0;
	assert(insert(Set!CopiedKey(), copied, key) !is null, "inserting into a small table succeeds");
	assert(contains(Set!CopiedKey(), copied, key), "the key is found by reference");
	assert(find(Set!CopiedKey(), copied, key) !is null, "the key is found by reference");
	assert(copyCount == 1, "only insert's by-value argument was copied");
	assert(finalizeCallCount == 0, "the copy was moved in, not ended");
	assert(key.data !is null, "the caller's key is untouched");
	remove(Set!CopiedKey(), copied, key);
	assert(copyCount == 1, "removing copies nothing");
	assert(finalizeCallCount == 1, "removing ended the stored copy");
	free(copied);
	assert(finalizeCallCount == 1, "freeing an emptied table ends nothing");
	assert(copied.isNull, "free nulled the handle");
}

@system unittest {
	// Hopscotch displacement: a default-neighborhood table is mostly full before growing, and keys stay findable through churn.
	auto table = create!ulong();
	assert(!table.isNull, "creating a table succeeds");
	scope(exit) free(table);
	size_t slots = capacity(table);
	foreach (ulong key; 0 .. 1 << 15) {
		assert(insert(Set!ulong(), table, key * 0x9E3779B97F4A7C15) !is null, "inserting scattered keys succeeds");
		if (capacity(table) == slots) continue;
		assert(slots < 1024 || key >= slots * 4 / 5, "a large table fills to 80% before growing");
		slots = capacity(table);
	}

	enum keyRange = 4096;
	bool[keyRange] present;
	auto churn = create!ulong();
	assert(!churn.isNull, "creating a table succeeds");
	scope(exit) free(churn);
	auto random = fp.algorithms.createRandom(1);
	foreach (step; 0 .. 20 * keyRange) {
		immutable key = fp.algorithms.randomBelow(random, keyRange);
		if (present[key] && step % 3 == 0) {
			remove(Set!ulong(), churn, cast(ulong) key);
			present[key] = false;
		} else {
			assert(insert(Set!ulong(), churn, key) !is null, "inserting during churn succeeds");
			present[key] = true;
		}
		if (step % 512 != 0) continue;
		assert(validateInvariants(Set!ulong(), churn), "the table stays consistent through churn");
		foreach (size_t probe; 0 .. keyRange)
			assert(contains(Set!ulong(), churn, cast(ulong) probe) == present[probe], "membership matches the model");
	}
	foreach (size_t probe; 0 .. keyRange)
		assert(contains(Set!ulong(), churn, cast(ulong) probe) == present[probe], "membership matches the model");
	assert(validateInvariants(Set!ulong(), churn), "the churned table is consistent");
	assert(validateInvariants(Set!ulong(), table), "the filled table is consistent");
	assert(validateInvariants(Set!ulong(), HashTable!ulong.init), "a null table holds the invariants");
	fp.dynarray.DynamicArray!int array;
	assert(fp.dynarray.pushBack(array, 1), "pushing a small array succeeds");
	assert(!validateInvariants(Set!int(), HashTable!int(array.ptr)), "a dynarray fails the table invariants");
	fp.dynarray.free(array);
	// A neighborhood bit naming an empty slot is caught.
	*slotBitsAt(churn.ptr, 0) ^= 1;
	assert(!validateInvariants(Set!ulong(), churn), "corrupted state fails invariant check");
	*slotBitsAt(churn.ptr, 0) ^= 1;
}

@system unittest {
	auto table = create!int();
	scope(exit) free(table);
	foreach (i; 1 .. 4)
		assert(insert(Set!int(), table, i) !is null, "inserting into a small table succeeds");
	foreach (key; occupied(table))
		*key *= 10;
	assert(rehash(Set!int(), table, 0), "rehashing changed keys succeeds");
	assert(contains(Set!int(), table, 10), "a rehash finds keys changed in place");
	assert(contains(Set!int(), table, 20), "a rehash finds keys changed in place");
	assert(contains(Set!int(), table, 30), "a rehash finds keys changed in place");
	assert(!contains(Set!int(), table, 1), "the old keys are gone");
	static assert(is(typeof(occupied(cast(const) table).front()) == const(int)*), "iterating a const table yields const pointers");

	// Keys rewritten to one value outnumber a neighborhood: a plain rehash cannot place them; deduplicate keeps one and ends the rest.
	auto crowded = create!Tracked();
	scope(exit) free(crowded);
	immutable size_t many = 4 * Config.init.neighborhoodSize;
	foreach (i; 0 .. many)
		assert(insert(Set!Tracked(), crowded, Tracked(cast(int) i, true)) !is null, "inserting distinct keys succeeds");
	foreach (key; occupied(crowded))
		key.value = 5;
	finalizeCallCount = 0;
	assert(!rehash(Set!Tracked(), crowded, 0), "equal keys outnumbering a neighborhood cannot be placed");
	assert(countOccupied(crowded) == many, "a failed rehash keeps every slot");
	assert(finalizeCallCount == 0, "a failed rehash ends nothing");
	foreach (budget; 0 .. 16) {
		const previous = fp.testing.limitAllocations(budget);
		immutable rehashed = rehash(Set!Tracked(), crowded, 0, KeyUniqueness.deduplicate);
		fp.testing.restoreAllocator(previous);
		if (!rehashed) {
			assert(countOccupied(crowded) == many, "a refused deduplicating rehash keeps every slot");
			assert(finalizeCallCount == 0, "a refused deduplicating rehash ends nothing");
			continue;
		}
		assert(countOccupied(crowded) == 1, "deduplicating keeps one slot for the key");
		assert(contains(Set!Tracked(), crowded, Tracked(5)), "the kept slot is found");
		assert(finalizeCallCount == many - 1, "the dropped duplicates were ended");
		assert(validateInvariants(Set!Tracked(), crowded), "the deduplicated table is consistent");
		break;
	}
	assert(countOccupied(crowded) == 1, "some budget let the deduplication through");

	// The same for slots without hooks, which rebuild by copying bytes: a refusal at any allocation leaves the table as it was.
	auto twins = create!int();
	scope(exit) free(twins);
	foreach (i; 1 .. 4)
		assert(insert(Set!int(), twins, i) !is null, "inserting into a small table succeeds");
	foreach (key; occupied(twins))
		*key = 5;
	foreach (budget; 0 .. 16) {
		const previous = fp.testing.limitAllocations(budget);
		immutable rehashed = rehash(Set!int(), twins, 0, KeyUniqueness.deduplicate);
		fp.testing.restoreAllocator(previous);
		if (!rehashed) {
			assert(countOccupied(twins) == 3, "a refused deduplicating rehash keeps every slot");
			continue;
		}
		assert(countOccupied(twins) == 1, "deduplicating keeps one slot for the key");
		assert(contains(Set!int(), twins, 5), "the kept slot is found");
		assert(validateInvariants(Set!int(), twins), "the deduplicated table is consistent");
		break;
	}
	assert(countOccupied(twins) == 1, "some budget let the deduplication through");
}

@system unittest {
	fp.dynarray.DynamicArray!(const(char)[]) names;
	scope(exit) fp.dynarray.free(names);
	static immutable string[] words = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota", "kappa"];
	foreach (word; words)
		assert(fp.dynarray.pushBack(names, word), "pushing a small array succeeds");
	auto ids = create!uint();
	assert(!ids.isNull, "creating a table succeeds");
	scope(exit) free(ids);
	foreach (uint i; 0 .. cast(uint) words.length)
		assert(*insert(Names(names), ids, i) == i, "each handle is stored");
	assert(capacity(ids) > 8, "ten handles grew the table");
	assert(validateInvariants(Names(names), ids), "the handle table is consistent");
	assert(*find(Names(names), ids, "gamma") == 2, "a handle is found by its name");
	assert(find(Names(names), ids, "omega") is null, "an absent name finds nothing");
	assert(*insert(Names(names), ids, 2) == 2, "inserting a present handle returns it");
	assert(ids[positionOf(Names(names), ids, "gamma")] == 2, "a name's position holds its handle");
	remove(Names(names), ids, "beta");
	assert(!contains(Names(names), ids, "beta"), "a removed name is gone");
	assert(contains(Names(names), ids, "alpha"), "other names stay");

	// Changing a name in the caller's storage leaves the table stale until a rehash.
	names[0] = "omega";
	assert(!validateInvariants(Names(names), ids), "a key changed in place breaks the hashing invariants");
	assert(!contains(Names(names), ids, "omega"), "a changed key is not found by its new name");
	assert(rehash(Names(names), ids, 0), "rehashing after a change succeeds");
	assert(validateInvariants(Names(names), ids), "a rehash restores the invariants");
	assert(*find(Names(names), ids, "omega") == 0, "after a rehash the new name finds its handle");
	assert(!contains(Names(names), ids, "alpha"), "after a rehash the old name is gone");

	// Two handles whose names became equal: a deduplicating rehash keeps the first in slot order.
	names[3] = "gamma";
	assert(rehash(Names(names), ids, 0, KeyUniqueness.deduplicate), "a deduplicating rehash succeeds");
	assert(validateInvariants(Names(names), ids), "the deduplicated table is consistent");
	size_t gammas = 0;
	foreach (id; occupied(ids))
		gammas += names[*id] == "gamma";
	assert(gammas == 1, "one handle per equal name is kept");
	assert(contains(Names(names), ids, "gamma"), "the kept handle is found");

	// A slot whose key was changed in place is removed by position from its true home, leaving the table consistent.
	immutable thetaPosition = positionOf(Names(names), ids, "theta");
	assert(thetaPosition != fp.pointer.notFound, "theta is in the table");
	names[7] = "changed in place";
	removeAtPosition(Names(names), ids, thetaPosition);
	assert(validateInvariants(ids), "removing a changed slot keeps the bitmaps consistent");
	assert(validateInvariants(Names(names), ids), "every remaining key is still in its home's neighborhood");
	assert(contains(Names(names), ids, "iota"), "the other keys are still found");
}

@system unittest {
	enum size_t keys = 64, steps = 4000;
	foreach (ulong seed; 1 .. 5) {
		auto random = fp.algorithms.createRandom(seed);
		bool[keys] inSet, inHandles;
		Config config;
		config.baseSize = 1 + fp.algorithms.randomBelow(random, 8);
		config.neighborhoodSize = 1 + fp.algorithms.randomBelow(random, maxNeighborhoodSize);
		auto set = create!int(config);
		auto handles = create!uint(config);
		assert(!set.isNull, "creating a table succeeds");
		assert(!handles.isNull, "creating a table succeeds");
		static char[2][keys] buffers;
		fp.dynarray.DynamicArray!(const(char)[]) names;
		foreach (i; 0 .. keys) {
			buffers[i][0] = cast(char) ('A' + i % 26);
			buffers[i][1] = cast(char) ('0' + i / 26);
			assert(fp.dynarray.pushBack(names, cast(const(char)[]) buffers[i][]), "pushing a small array succeeds");
		}
		foreach (step; 0 .. steps) {
			immutable key = fp.algorithms.randomBelow(random, keys);
			immutable operation = fp.algorithms.randomBelow(random, 4);
			immutable refuse = fp.algorithms.randomBelow(random, 8) == 0;
			const previous = refuse ? fp.testing.limitAllocations(fp.algorithms.randomBelow(random, 2)) : fp.pointer.allocator;
			immutable setCapacity = capacity(set);
			immutable handleCapacity = capacity(handles);
			if (operation < 2) {
				immutable insertedSet = insert(Set!int(), set, cast(int) key) !is null;
				immutable insertedHandle = insert(Names(names), handles, cast(uint) key) !is null;
				if (insertedSet) inSet[key] = true;
				if (insertedHandle) inHandles[key] = true;
				if (!insertedSet) {
					assert(capacity(set) >= setCapacity, "a refused insert never shrinks the table");
					assert(!contains(Set!int(), set, cast(int) key), "a refused insert stores nothing");
				}
				if (!insertedHandle) {
					assert(capacity(handles) >= handleCapacity, "a refused insert never shrinks the table");
					assert(!contains(Names(names), handles, names[key]), "a refused insert stores nothing");
				}
			} else if (operation == 2) {
				remove(Set!int(), set, cast(int) key);
				remove(Names(names), handles, names[key]);
				inSet[key] = false;
				inHandles[key] = false;
			} else {
				assert(rehash(Set!int(), set, 0) || refuse, "a rehash fails only when refused");
			}
			if (refuse) fp.testing.restoreAllocator(previous);
			if (step % 128 != 0) continue;
			assert(validateInvariants(Set!int(), set), "the set stays consistent");
			assert(validateInvariants(Names(names), handles), "the handle table stays consistent");
			foreach (checked; 0 .. keys) {
				assert(contains(Set!int(), set, cast(int) checked) == inSet[checked], "set membership matches the model");
				assert(contains(Names(names), handles, names[checked]) == inHandles[checked], "handle membership matches the model");
			}
		}
		free(set);
		free(handles);
		fp.dynarray.free(names);
	}

	// Custom `moveTo` is honored across hops and rebuilds, and a refused rebuild leaves the table intact.
	static int moveCount;
	static struct MoveTracked {
		int value;

		void moveTo(ref MoveTracked destination) @nogc nothrow {
			++moveCount;
			destination.value = value;
			value = 0;
		}

		static bool equal(ref const MoveTracked first, ref const MoveTracked second) @nogc nothrow { return first.value == second.value; }
		static size_t contentHash(ref const MoveTracked tracked) @nogc nothrow { return cast(size_t) tracked.value; }
	}
	moveCount = 0;
	Config moveConfig;
	moveConfig.baseSize = 4;
	moveConfig.neighborhoodSize = 2;
	auto moved = create!MoveTracked(moveConfig);
	scope(exit) free(moved);
	foreach (i; 1 .. 20)
		assert(insert(Set!MoveTracked(), moved, MoveTracked(i)) !is null, "inserting with small neighborhoods succeeds");
	assert(moveCount >= 20, "every stored key moved in through moveTo");
	assert(validateInvariants(Set!MoveTracked(), moved), "the table stays consistent");
	const previous = fp.testing.limitAllocations(0);
	assert(!rehash(Set!MoveTracked(), moved, 0), "a rehash with no allocation allowed is refused");
	fp.testing.restoreAllocator(previous);
	foreach (i; 1 .. 20)
		assert(contains(Set!MoveTracked(), moved, MoveTracked(i)), "a refused rehash keeps every key");

	// A full neighborhood makes room by hopping a neighbour aside through its `moveTo`: 8 shares home 0 with 0, so 1 moves to slot 2.
	Config hopConfig;
	hopConfig.baseSize = 8;
	hopConfig.neighborhoodSize = 2;
	auto hopped = create!MoveTracked(hopConfig);
	scope(exit) free(hopped);
	assert(insert(Set!MoveTracked(), hopped, MoveTracked(0)) !is null, "inserting at its home succeeds");
	assert(insert(Set!MoveTracked(), hopped, MoveTracked(1)) !is null, "inserting at its home succeeds");
	immutable movesBefore = moveCount;
	assert(insert(Set!MoveTracked(), hopped, MoveTracked(8)) !is null, "inserting into a full neighborhood hops a slot aside");
	assert(moveCount > movesBefore, "the hop moved a slot through moveTo");
	assert(capacity(hopped) == 8, "a hop needs no growth");
	assert(hopped[2].value == 1, "1 was hopped to slot 2");
	assert(hopped[1].value == 8, "8 took slot 1 in its home's neighborhood");
	assert(validateInvariants(Set!MoveTracked(), hopped), "the table stays consistent after the hop");
}
