/// A hopscotch-hashing, open-addressing hash table on top of `fp.dynarray`, whose keys a view describes.
/// A table is a plain `Slot*` to its slots, so it indexes like any fat pointer; every slot sits within `Config.neighborhoodSize` slots of the slot its key's hash selects.
/// An insert whose neighborhood is full moves other slots, each within its own neighborhood, to free a slot in it, and grows the table only when no such moves exist; so an insert may move slots, and a pointer into the table lasts only until the next insert.
///
/// A view is a small struct, passed to every call that hashes, with these protocol members:
/// - `Slot`, what each slot stores: a whole entry, or a handle into storage the caller keeps.
/// - `Key`, what a lookup is by.
/// - `keyOf(ref const Slot)`, the key a slot stands for; for a handle it reads the caller's storage.
/// - Optionally `hash(key)` and `equal(a, b)` over keys; without them, keys hash and compare through `fp.lifecycle.contentHash` and `fp.lifecycle.equal`.
///
/// `Set!T` is the view whose slots are their own keys.
/// The view must resolve every stored slot whenever a call hashes slots: an insert that grows the table, `remove`, `removeAtPosition`, `rehash` and `validate`.
/// When the key a stored slot resolves to changes, whether written in place or changed in the caller's storage, the table cannot find it until `rehash`.
///
/// A slot type that declares a lifetime (see `fp.lifecycle`) is moved into its slot and ended when it is removed or the table freed.
/// `insert` and `insertNew` take over the slot they are given, moving it into the table or ending it when it is not stored; lookups take their key by reference and copy nothing.
/// An owning slot type should end its lifetime with `finalize` rather than `~this`, since a `~this` would also run on the copy `insert` is passed.
/// A null `Slot*` is not a table: make one with `create`.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 42) !is null);
/// assert(contains(Set!int(), table, 42) && !contains(Set!int(), table, 7));
///
/// // A handle table: its slots are indices into names the caller keeps.
/// static struct ByName {
/// 	alias Slot = uint;
/// 	alias Key = const(char)[];
/// 	const(char[])[] names;
/// 	const(char)[] keyOf(ref const uint i) const @nogc nothrow { return names[i]; }
/// 	size_t hash(const(char)[] key) const @nogc nothrow { return cast(size_t) fp.algorithms.hashBytes(cast(const(ubyte)[]) key); }
/// 	bool equal(const(char)[] a, const(char)[] b) const @nogc nothrow { return a == b; }
/// }
/// static immutable string[] names = ["zero", "one"];
/// uint* ids = create!uint();
/// scope(exit) free(ids);
/// assert(insert(ByName(names), ids, 0) !is null && insert(ByName(names), ids, 1) !is null);
/// assert(*find(ByName(names), ids, "one") == 1 && find(ByName(names), ids, "two") is null);
/// ---
module fp.hashtable;

static import core.stdc.string;
static import core.checkedint;

static import fp.lifecycle;
static import fp.pointer;
static import fp.dynarray;
version(unittest) {
	static import fp.algorithms;
	static import fp.testing;
}
public import fp.pointer : notFound;


@nogc nothrow:


// --- views -------------------------------------------------------------------

/// Whether `View` is a hash table view: it has `Slot`, `Key` and `keyOf`.
///
/// Examples:
/// ---
/// static assert(isView!(Set!int) && !isView!int);
/// ---
enum isView(View) = is(View.Slot) && is(View.Key) && is(typeof((ref View v, ref const View.Slot s) => v.keyOf(s)));

/// The view whose slots are their own keys, hashed and compared through `fp.lifecycle.contentHash` and `fp.lifecycle.equal`.
/// A `T` that owns memory must declare `contentHash` and `equal` for it.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 3) !is null && contains(Set!int(), table, 3));
/// ---
struct Set(T) {
	alias Slot = T; /// A slot holds its key.
	alias Key = T; /// Ditto

	/// The key slot `slot` holds: itself.
	///
	/// Examples:
	/// ---
	/// int x = 4;
	/// assert(Set!int().keyOf(x) is x);
	/// ---
	ref const(T) keyOf(return ref const T slot) const { return slot; }
}

private size_t hashKey(View, K)(ref View view, auto ref const K key) {
	static if (__traits(hasMember, View, "hash")) return view.hash(key);
	else {
		static assert(is(K == View.Key), View.stringof ~ ": a key of another type needs the view's own hash and equal");
		return fp.lifecycle.contentHash(key);
	}
}

private bool keysEqual(View, J, K)(ref View view, auto ref const J stored, auto ref const K key) {
	static if (__traits(hasMember, View, "equal")) return view.equal(stored, key);
	else {
		static assert(is(K == View.Key), View.stringof ~ ": a key of another type needs the view's own hash and equal");
		return fp.lifecycle.equal(stored, key);
	}
}



// --- types and layout --------------------------------------------------------

/// How a table is sized.
///
/// Examples:
/// ---
/// Config config;
/// config.baseSize = 16;
/// int* table = create!int(config);
/// scope(exit) free(table);
/// assert(capacity(table) == 16);
/// ---
struct Config {
	size_t baseSize = 8; /// The number of slots `create` allocates, which must be greater than zero.
	/// How far past its home slot a slot's key may sit: from 1 to `maxNeighborhoodSize`.
	/// The widest lets a table fill to about 90% before it grows; 8 grows it at about half.
	size_t neighborhoodSize = maxNeighborhoodSize;
	size_t maxFailRetries = 8; /// How many times one insert may grow the table before giving up.
}


/// A hash table's header, in front of the dynarray header its slots have, after the padding that aligns the slots.
/// `entryInfos` holds one word per slot: bit `i` set means slot `home + i` holds a key whose hash selects this slot, and `occupiedBit` means this slot itself is occupied.
package struct Header {
	private ubyte[fp.pointer.headerPadding!((size_t*).sizeof + Config.sizeof + fp.dynarray.Header.sizeof)] padding;
	size_t* entryInfos; /// A dynarray parallel to the slots.
	Config config; /// The configuration the table was created with.
	fp.dynarray.Header base; /// The slots' dynarray header.
}

/// The largest `Config.neighborhoodSize`: each slot's `entryInfos` word needs one bit per neighborhood offset, below `occupiedBit`.
enum size_t maxNeighborhoodSize = 31;

private enum size_t occupiedBit = size_t(1) << maxNeighborhoodSize;

// wrapper: names the header lookup for a hash table header
/// The header in front of table `p`.
/// For null it returns a zeroed shared dummy, so queries on a null table read as empty rather than faulting.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(headerOf(table).config.baseSize == 8);
/// assert(headerOf(null).entryInfos is null);
/// ---
package Header* headerOf(inout void* p) {
	return fp.pointer.containerHeaderOf!Header(p);
}


private size_t* entryInfoAt(inout void* table, size_t index) @trusted {
	assert(index < fp.pointer.length(headerOf(table).entryInfos), "fp.hashtable: a slot past the table");
	assert(fp.pointer.length(headerOf(table).entryInfos) == fp.pointer.length(table), "fp.hashtable: the entry infos and the slots disagree in length");
	return headerOf(table).entryInfos + index;
}

private bool entryOccupied(inout void* table, size_t index) @trusted {
	return (*entryInfoAt(table, index) & occupiedBit) != 0;
}

private void setEntryOccupied(inout void* table, size_t index, bool state) @trusted {
	if (state) *entryInfoAt(table, index) |= occupiedBit;
	else *entryInfoAt(table, index) &= ~occupiedBit;
}

// The slot a key hashing to `hash` belongs in.
private size_t homeOf(inout void* table, size_t hash) @trusted {
	assert(fp.pointer.length(table) > 0, "fp.hashtable: hashing into a table with no slots");
	return hash % fp.pointer.length(table);
}

private size_t hashDistance(inout void* table, size_t home, size_t position) @trusted {
	immutable size = fp.pointer.length(table);
	assert(home < size && position < size, "fp.hashtable: a slot past the table");
	immutable distance = position < home ? size - home + position : position - home;
	assert(distance < size, "fp.hashtable: a distance past the table");
	return distance;
}

// How far past its home an insert looks for a free slot to hop back into its neighborhood; beyond it the table grows.
private enum size_t maxProbe = 1024;

// Moves the latest-homed slot within reach before `free` into it, returning the slot it vacated, or `fp.pointer.notFound`.
private size_t hopInto(View, S)(ref View view, S* table, size_t free) @trusted {
	immutable neighborhoodSize = headerOf(table).config.neighborhoodSize, size = fp.pointer.length(table);
	foreach_reverse (back; 1 .. neighborhoodSize) {
		immutable home = (free + size - back) % size;
		immutable info = *entryInfoAt(table, home);
		foreach (i; 0 .. back) {
			if ((info & (size_t(1) << i)) == 0) continue;
			immutable from = (home + i) % size;
			assert(homeOf(table, hashKey(view, view.keyOf(table[from]))) == home, "fp.hashtable: a home lists a slot that hashes elsewhere");
			core.stdc.string.memcpy(table + free, table + from, S.sizeof);
			*entryInfoAt(table, home) = (info & ~(size_t(1) << i)) | (size_t(1) << back);
			setEntryOccupied(table, free, true);
			setEntryOccupied(table, from, false);
			return from;
		}
	}
	return fp.pointer.notFound;
}

// A free slot in `home`'s neighborhood, or `fp.pointer.notFound`.
// A farther one is hopped back, hopscotch-style, by moving slots that stay near home into it.
private size_t findEmptyHashPosition(View, S)(ref View view, S* table, size_t home) @trusted {
	immutable neighborhoodSize = headerOf(table).config.neighborhoodSize;
	immutable size = fp.pointer.length(table);
	assert(home < size, "fp.hashtable: a home past the table");
	assert(neighborhoodSize > 0 && neighborhoodSize <= maxNeighborhoodSize, "fp.hashtable: a neighborhood outside its bounds");
	immutable reach = neighborhoodSize < size ? neighborhoodSize : size;
	foreach (i; 0 .. reach) {
		immutable probe = (home + i) % size;
		if (!entryOccupied(table, probe))
			return probe;
	}
	if (neighborhoodSize >= size) return fp.pointer.notFound;

	size_t free = fp.pointer.notFound;
	foreach (i; reach .. (size < maxProbe ? size : maxProbe)) {
		immutable probe = (home + i) % size;
		if (entryOccupied(table, probe)) continue;
		free = probe;
		break;
	}
	if (free == fp.pointer.notFound) return fp.pointer.notFound;
	while (hashDistance(table, home, free) >= neighborhoodSize) {
		immutable from = hopInto(view, table, free);
		if (from == fp.pointer.notFound) return fp.pointer.notFound;
		assert(!entryOccupied(table, from), "fp.hashtable: a hop left its old slot occupied");
		assert(hashDistance(table, home, from) < hashDistance(table, home, free), "fp.hashtable: a hop that does not bring the free slot nearer home");
		free = from;
	}
	assert(!entryOccupied(table, free) && hashDistance(table, home, free) < neighborhoodSize, "fp.hashtable: the free slot found is taken or out of reach");
	return free;
}


// --- queries -----------------------------------------------------------------

/// Whether `p` is a hash table (as opposed to null or another kind of fat pointer).
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(valid(table));
/// assert(!valid(null));
/// ---
bool valid(inout void* p) @trusted {
	// The tag check reads only the shared 16-byte header: this module's is larger and would overrun a fat pointer that is not a table.
	return fp.pointer.valid(p) && fp.pointer.headerOf(p).type == fp.pointer.PointerType.hashTable;
}


/// The number of slots in table `p`, occupied or not.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(capacity(table) == 8);
/// ---
size_t capacity(inout void* p) @trusted {
	if (!valid(p)) return 0;
	assert(headerOf(p).base.capacity == fp.pointer.length(p), "fp.hashtable: a table's capacity is its slot count");
	assert(headerOf(p).base.capacity > 0, "fp.hashtable: a table with no slots");
	return headerOf(p).base.capacity;
}

/// Whether every invariant of `table` holds under `view`: each slot lies within its home's neighborhood, the home's neighborhood bits name exactly the slots homed there, and no bit names an empty slot.
/// Null holds them as an empty table does.
/// It hashes every slot, so it is for tests and audits, and it fails while a key that changed awaits `rehash`.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 3) !is null);
/// assert(validate(Set!int(), table));
/// ---
bool validate(View, S)(View view, inout S* table) @trusted if (isView!View && is(S == View.Slot)) {
	if (table is null) return true;
	if (!valid(table)) return false;
	immutable size = fp.pointer.length(table), neighborhoodSize = headerOf(table).config.neighborhoodSize;
	if (size == 0 || neighborhoodSize == 0 || neighborhoodSize > maxNeighborhoodSize || fp.pointer.length(headerOf(table).entryInfos) != size) return false;
	size_t occupiedSlots = 0, homedSlots = 0;
	foreach (position; 0 .. size) {
		immutable info = *entryInfoAt(table, position);
		foreach (i; 0 .. maxNeighborhoodSize) {
			if ((info & (size_t(1) << i)) == 0) continue;
			if (i >= neighborhoodSize || !entryOccupied(table, (position + i) % size)) return false;
			++homedSlots;
		}
		if (!entryOccupied(table, position)) continue;
		++occupiedSlots;
		immutable home = homeOf(table, hashKey(view, view.keyOf(table[position])));
		immutable distance = hashDistance(table, home, position);
		if (distance >= neighborhoodSize || (*entryInfoAt(table, home) & (size_t(1) << distance)) == 0) return false;
	}
	return homedSlots == occupiedSlots;
}


// --- creation and freeing ----------------------------------------------------

/// Creates an empty table with `config.baseSize` slots, or returns null if the allocator refused or the slots' byte count would overflow.
///
/// Examples:
/// ---
/// long* table = create!long();
/// scope(exit) free(table);
/// assert(table !is null && capacity(table) == 8);
/// ---
S* create(S)(Config config = Config.init) @trusted {
	mixin fp.pointer.requireAlignable!S;
	assert(config.baseSize > 0, "fp.hashtable.create: a table with no slots");
	assert(config.neighborhoodSize > 0 && config.neighborhoodSize <= maxNeighborhoodSize, "fp.hashtable.create: a neighborhood outside its bounds");
	bool overflow = false;
	immutable slotBytes = core.checkedint.mulu(S.sizeof, config.baseSize, overflow);
	if (overflow) return null;
	S* output = cast(S*) fp.pointer.allocateContainer!Header(slotBytes, fp.pointer.PointerType.hashTable);
	if (output is null) return null;
	Header* header = headerOf(output);
	header.base.capacity = config.baseSize;
	header.base.base.size = config.baseSize;
	header.config = config;
	header.entryInfos = fp.dynarray.create!size_t(config.baseSize);
	if (header.entryInfos is null) {
		cast(void)fp.pointer.allocator(header, 0);
		return null;
	}
	core.stdc.string.memset(header.entryInfos, 0, size_t.sizeof * config.baseSize);
	fp.lifecycle.emptySlots(output, config.baseSize);
	assert(valid(output) && fp.pointer.length(output) == config.baseSize, "fp.hashtable: create made the wrong number of slots");
	assert(occupiedCount(output) == 0, "fp.hashtable: a new table holds slots");
	return output;
}

// The occupied slots of `table`, counted; for asserts, since a table keeps no count.
private size_t occupiedCount(S)(inout S* table) @trusted {
	size_t count = 0;
	foreach (i; 0 .. fp.pointer.length(table)) count += entryOccupied(table, i);
	assert(count <= fp.pointer.length(table), "fp.hashtable: more slots occupied than there are");
	return count;
}

// Frees `table` without ending its slots, for when they have been moved elsewhere.
private void release(S)(S* table) @trusted {
	assert(valid(table), "fp.hashtable: releasing something other than a table");
	assert(fp.dynarray.valid(headerOf(table).entryInfos), "fp.hashtable: a table without its entry infos");
	fp.dynarray.free(headerOf(table).entryInfos);
	cast(void)fp.pointer.allocator(headerOf(table), 0);
}

/// Ends every occupied slot's lifetime, frees the table and sets `table` to null.
/// Freeing null, or a pointer that is not a table, is a no-op.
///
/// Examples:
/// ---
/// int* table = create!int();
/// free(table);
/// assert(table is null);
/// free(table);
/// ---
void free(S)(ref S* table) @trusted {
	// Neither null nor a non-table can be freed through `headerOf`: the shared dummy, or a header too small for this module's.
	if (!valid(table)) return;
	assert(fp.pointer.length(headerOf(table).entryInfos) == fp.pointer.length(table), "fp.hashtable.free: the entry infos and the slots disagree in length");
	static if (!fp.lifecycle.isBitMoveable!S)
		foreach (i; 0 .. fp.pointer.length(table))
			if (entryOccupied(table, i)) fp.lifecycle.endLifetime(table[i]);
	release(table);
	table = null;
}

/// A new table with the same config and layout as `source` holding a copy of every slot in it, or null if `source` is not a table, the allocator refused, or a slot's copy was refused.
/// Slots are copied through `fp.lifecycle.copyInto` into the positions they hold in `source`, so a copy must hash as its original does, as a correct copy of an owning type does.
/// It hashes nothing, so it needs no view.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 3) !is null);
/// int* copy = clone(table);
/// scope(exit) free(copy);
/// assert(copy !is table && contains(Set!int(), copy, 3));
/// ---
S* clone(S)(inout S* source) @trusted {
	if (!valid(source)) return null;
	Config config = headerOf(source).config;
	config.baseSize = fp.pointer.length(source);
	S* fresh = create!S(config);
	if (fresh is null) return null;
	foreach (i; 0 .. fp.pointer.length(source)) {
		if (!entryOccupied(source, i)) continue;
		if (!fp.lifecycle.copyInto(fresh[i], *cast(S*) (source + i))) {
			free(fresh); // the slots marked occupied so far are ended with the table
			return null;
		}
		setEntryOccupied(fresh, i, true);
	}
	core.stdc.string.memcpy(headerOf(fresh).entryInfos, headerOf(source).entryInfos, size_t.sizeof * fp.pointer.length(source));
	assert(occupiedCount(fresh) == occupiedCount(source), "fp.hashtable: a clone with a different number of slots");
	return fresh;
}


// --- growth and insertion ----------------------------------------------------

// bounded: the table's `maxFailRetries`, which `failures` counts towards, through `rebuild`
// Claims a free slot for a key hashing to `hash`, growing the table if its neighborhood is full, and returns it, or `fp.pointer.notFound`.
private size_t claim(View, S)(ref View view, ref S* table, size_t hash, size_t failures) @trusted {
	assert(valid(table), "fp.hashtable: not a table; make one with create");
	assert(failures <= headerOf(table).config.maxFailRetries, "fp.hashtable: grown more times than maxFailRetries allows");
	immutable home = homeOf(table, hash);
	immutable position = findEmptyHashPosition(view, table, home);
	if (position == fp.pointer.notFound) {
		if (failures >= headerOf(table).config.maxFailRetries) return fp.pointer.notFound;
		if (rebuild(view, table, 2 * fp.pointer.length(table), failures + 1) != fp.pointer.notFound) return fp.pointer.notFound;
		return claim(view, table, hash, failures + 1);
	}
	*entryInfoAt(table, home) |= (size_t(1) << hashDistance(table, home, position));
	setEntryOccupied(table, position, true);
	assert(hashDistance(table, home, position) < headerOf(table).config.neighborhoodSize, "fp.hashtable: a slot claimed outside its neighborhood");
	return position;
}

// bounded: the table's `maxFailRetries`, which `failures` counts towards, through `claim`
// Moves every slot into a fresh table of `newSize` slots, which replaces `table` only once all are placed; with `distinct`, only the first of slots whose keys are equal, the others ended.
// Returns what `rehash` does.
private size_t rebuild(View, S)(ref View view, ref S* table, size_t newSize, size_t failures, bool distinct = false) @trusted {
	assert(valid(table), "fp.hashtable: rebuilding something other than a table");
	assert(newSize >= occupiedCount(table), "fp.hashtable: rebuilding into fewer slots than are occupied");
	Config config = headerOf(table).config;
	config.baseSize = newSize;
	S* fresh = create!S(config);
	if (fresh is null) return fp.pointer.allocationRefused;

	size_t* dropped = null; // slots of `table` whose keys an earlier slot already holds, ended once `fresh` replaces it
	scope(exit) fp.dynarray.free(dropped);
	foreach (i; 0 .. fp.pointer.length(table)) {
		if (!entryOccupied(table, i)) continue;
		if (distinct && locate(view, fresh, view.keyOf(table[i])) != fp.pointer.notFound) {
			if (fp.dynarray.pushBack(dropped, i)) continue;
			release(fresh);
			return fp.pointer.allocationRefused;
		}
		immutable position = claim(view, fresh, hashKey(view, view.keyOf(table[i])), failures);
		if (position == fp.pointer.notFound) {
			release(fresh);
			return i;
		}
		core.stdc.string.memcpy(fresh + position, table + i, S.sizeof);
	}
	static if (!fp.lifecycle.isBitMoveable!S)
		foreach (i; fp.dynarray.slice(dropped)) fp.lifecycle.endLifetime(table[i]);
	immutable slots = occupiedCount(table);
	release(table);
	table = fresh;
	assert(validate(view, table), "fp.hashtable: a rebuild broke the table's invariants");
	assert(occupiedCount(table) == slots - fp.dynarray.length(dropped), "fp.hashtable: a rebuild lost or gained slots");
	return fp.pointer.notFound;
}

/// Rebuilds the table by moving every slot into a fresh one of the same size, which may grow if a slot cannot be placed; `failures` counts the growths already spent against `Config.maxFailRetries`.
/// With `distinct`, only the first, in slot order, of slots whose keys are equal is kept and the others are ended, as a table needs after its keys changed so that some became equal: equal keys share a neighborhood, so past its size they cannot all be placed.
/// Returns true on success.
/// Returns false if the fresh table could not be allocated or a slot could not be placed, leaving the table as it was.
/// A null `table` is not a table, so it is left alone and reported as success.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 1) !is null && insert(Set!int(), table, 2) !is null);
/// foreach (key; occupied(table)) *key = 7; // both keys rewritten to one
/// assert(rehash(Set!int(), table, 0, true) && contains(Set!int(), table, 7));
/// size_t kept = 0;
/// foreach (key; occupied(table)) ++kept;
/// assert(kept == 1);
///
/// int* nothing = null;
/// assert(rehash(Set!int(), nothing, 0));
/// ---
bool rehash(View, S)(View view, ref S* table, size_t failures, bool distinct = false) if (isView!View && is(S == View.Slot)) {
	if (!valid(table)) return true;
	immutable slots = fp.pointer.length(table);
	immutable rebuilt = rebuild(view, table, slots, failures, distinct) == fp.pointer.notFound;
	assert(valid(table) && fp.pointer.length(table) >= slots, "fp.hashtable.rehash: lost the table or shrank it");
	return rebuilt;
}


// Places `slot` without checking for a duplicate of its key, taking its lifetime over either way.
private S* place(View, S)(ref View view, ref S* table, ref S slot) @trusted {
	assert(valid(table), "fp.hashtable: not a table; make one with create");
	immutable position = claim(view, table, hashKey(view, view.keyOf(slot)), 0);
	if (position == fp.pointer.notFound) {
		fp.lifecycle.endLifetime(slot);
		return null;
	}
	static if (fp.lifecycle.isBitMoveable!S) core.stdc.string.memcpy(table + position, &slot, S.sizeof);
	else fp.lifecycle.moveInto(table[position], slot);
	return table + position;
}

// wrapper: by-value entry point to the by-ref place that insert shares
/// Inserts `slot` without checking whether its key is already present, so a duplicate is stored twice.
/// Returns a pointer to the stored slot, valid until the next insert, or null if the table could not make room, in which case it holds the same slots as before, though it may have grown.
/// Either way the call takes over `slot`'s lifetime: it is moved into the table, or ended when it is not stored.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(*insertNew(Set!int(), table, 3) == 3);
/// assert(contains(Set!int(), table, 3));
/// ---
S* insertNew(View, S)(View view, ref S* table, S slot) if (isView!View && is(S == View.Slot)) {
	return place(view, table, slot);
}

// The position of the slot whose key equals `key`, or `fp.pointer.notFound`, which a null table or non-table also gives.
private size_t locate(View, S, K)(ref View view, inout S* table, auto ref const K key) @trusted {
	// Null has no slots, so `homeOf` would divide by zero; a non-table's header is too small for this module's to read.
	if (!valid(table)) return fp.pointer.notFound;
	immutable neighborhoodSize = headerOf(table).config.neighborhoodSize, size = fp.pointer.length(table);
	assert(neighborhoodSize <= maxNeighborhoodSize, "fp.hashtable: a neighborhood past its bound");
	immutable home = homeOf(table, hashKey(view, key));
	immutable homeInfo = *entryInfoAt(table, home);
	foreach (i; 0 .. neighborhoodSize) {
		if ((homeInfo & (size_t(1) << i)) == 0) continue;
		immutable probe = (home + i) % size;
		assert(entryOccupied(table, probe), "fp.hashtable: a home lists an empty slot");
		if (keysEqual(view, view.keyOf(table[probe]), key)) return probe;
	}
	return fp.pointer.notFound;
}

/// Finds `slot`'s key, inserting `slot` if it is not already present.
/// Returns a pointer to the stored slot, valid until the next insert, or null if the table could not make room, in which case it holds the same slots as before, though it may have grown.
/// Either way the call takes over `slot`'s lifetime: it is moved into the table, or ended when its key is already there or it cannot be stored.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// int* first = insert(Set!int(), table, 5);
/// assert(*first == 5);
/// assert(insert(Set!int(), table, 5) is first);
/// ---
S* insert(View, S)(View view, ref S* table, S slot) if (isView!View && is(S == View.Slot)) {
	immutable position = locate(view, table, view.keyOf(slot));
	if (position != fp.pointer.notFound) {
		assert(entryOccupied(table, position), "fp.hashtable: found an empty slot");
		fp.lifecycle.endLifetime(slot);
		return table + position;
	}
	S* stored = place(view, table, slot);
	assert(stored is null || locate(view, table, view.keyOf(*stored)) == stored - table, "fp.hashtable: an inserted slot cannot be found");
	return stored;
}


// --- lookup ------------------------------------------------------------------

/// The position of the slot whose key equals `key`, or `fp.pointer.notFound`.
/// `key` may be of any type the view's `hash` and `equal` take.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// int* stored = insert(Set!int(), table, 1);
/// assert(table + positionOf(Set!int(), table, 1) is stored);
/// assert(positionOf(Set!int(), table, 2) == fp.pointer.notFound);
/// ---
size_t positionOf(View, S, K)(View view, inout S* table, auto ref const K key) if (isView!View && is(S == View.Slot)) {
	immutable position = locate(view, table, key);
	assert(position == fp.pointer.notFound || position < fp.pointer.length(table), "fp.hashtable.positionOf: a slot past the table");
	assert(position == fp.pointer.notFound || entryOccupied(table, position), "fp.hashtable.positionOf: an empty slot");
	return position;
}

/// A pointer to the slot whose key equals `key`, valid until the next insert, or null if there is none.
/// Changing the slot through it so that its key hashes differently leaves the table unable to find it until `rehash`.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 1) !is null);
/// assert(*find(Set!int(), table, 1) == 1);
/// assert(find(Set!int(), table, 2) is null);
/// ---
inout(S)* find(View, S, K)(View view, inout S* table, auto ref const K key) if (isView!View && is(S == View.Slot)) {
	immutable position = locate(view, table, key);
	assert(position == fp.pointer.notFound || entryOccupied(table, position), "fp.hashtable: found an empty slot");
	return position == fp.pointer.notFound ? null : table + position;
}

/// Whether a slot whose key equals `key` is in the table.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(!contains(Set!int(), table, 1));
/// assert(insert(Set!int(), table, 1) !is null);
/// assert(contains(Set!int(), table, 1));
/// ---
bool contains(View, S, K)(View view, inout S* table, auto ref const K key) if (isView!View && is(S == View.Slot)) {
	return locate(view, table, key) != fp.pointer.notFound;
}


// --- removal -----------------------------------------------------------------

/// Ends and removes the slot at `position` of `table`, which must be occupied, clears its bit in its home's neighborhood, and leaves the slot empty.
/// A `table` that is not a table is left alone, since this module's header does not fit in front of it.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 1) !is null);
/// removeAtPosition(Set!int(), table, positionOf(Set!int(), table, 1));
/// assert(!contains(Set!int(), table, 1));
/// ---
void removeAtPosition(View, S)(View view, S* table, size_t position) @trusted if (isView!View && is(S == View.Slot)) {
	if (!valid(table)) return;
	assert(position < fp.pointer.length(table), "fp.hashtable: removing a slot past the table");
	assert(entryOccupied(table, position), "fp.hashtable: removing an empty slot");
	// Hashed before ending, which may release what the hash reads.
	immutable home = homeOf(table, hashKey(view, view.keyOf(table[position])));
	fp.lifecycle.endLifetime(table[position]);
	fp.lifecycle.emptySlots(table + position, 1);
	assert((*entryInfoAt(table, home) & (size_t(1) << hashDistance(table, home, position))) != 0, "fp.hashtable: a slot its home did not list");
	*entryInfoAt(table, home) &= ~(size_t(1) << hashDistance(table, home, position));
	setEntryOccupied(table, position, false);
}

/// Removes and ends the slot whose key equals `key`, if there is one.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 1) !is null);
/// remove(Set!int(), table, 1);
/// assert(!contains(Set!int(), table, 1));
/// remove(Set!int(), table, 1); // absent: a no-op
/// ---
void remove(View, S, K)(View view, S* table, auto ref const K key) if (isView!View && is(S == View.Slot)) {
	immutable position = locate(view, table, key);
	if (position == fp.pointer.notFound) return;
	removeAtPosition(view, table, position);
	assert(!entryOccupied(table, position), "fp.hashtable.remove: the slot is still occupied");
}


// --- iteration ---------------------------------------------------------------

/// An input range over the occupied slots of a table, from `occupied`.
/// It yields a pointer to each slot, in slot order, mutable when the table is.
/// Changing a slot through it so that its key hashes differently leaves the table unable to find it until `rehash`.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// assert(insert(Set!int(), table, 1) !is null);
/// HashtableIterator!int slots = occupied(table);
/// assert(!slots.empty && *slots.front == 1);
/// ---
struct HashtableIterator(T) {
	private T* table;
	private size_t index;

	/// Whether every occupied slot has been visited, the current slot, and moving to the next one: the input range primitives.
	///
	/// Examples:
	/// ---
	/// int* table = create!int();
	/// scope(exit) free(table);
	/// assert(insert(Set!int(), table, 1) !is null);
	/// auto slots = occupied(table);
	/// assert(*slots.front == 1);
	/// slots.popFront();
	/// assert(slots.empty);
	/// ---
	bool empty() const @trusted { return index >= fp.pointer.length(table); }
	/// Ditto
	T* front() {
		assert(!empty, "fp.hashtable: front of a finished iteration");
		assert(entryOccupied(cast(void*) table, index), "fp.hashtable: an iteration stopped on an empty slot");
		return table + index;
	}
	/// Ditto
	void popFront() @trusted {
		assert(!empty, "fp.hashtable: popFront of a finished iteration");
		// `cast(void*)`: for a struct `T`, `const(T)*` is not implicitly convertible to the helpers' `inout void*`.
		do ++index;
		while (!empty && !entryOccupied(cast(void*) table, index));
	}
}

/// Iterates the slots in `table`, yielding `const` pointers for a `const` table and mutable ones otherwise.
///
/// Examples:
/// ---
/// int* table = create!int();
/// scope(exit) free(table);
/// foreach (i; 0 .. 3)
/// 	assert(insert(Set!int(), table, i) !is null);
/// int sum = 0;
/// foreach (slot; occupied(table))
/// 	sum += *slot;
/// assert(sum == 3);
/// ---
HashtableIterator!T occupied(T)(T* table) {
	HashtableIterator!T slots;
	slots.table = table;
	// A non-table has no slots to probe, so the range is empty rather than reading past a header too small for this module's.
	if (!valid(cast(void*) table)) { slots.index = fp.pointer.length(cast(void*) table); return slots; }
	if (!slots.empty && !entryOccupied(cast(void*) table, 0)) slots.popFront();
	assert(slots.empty || entryOccupied(cast(void*) table, slots.index), "fp.hashtable.occupied: an iteration starting on an empty slot");
	return slots;
}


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
		void finalize() @nogc nothrow { if (live) ++finalizeCallCount; live = false; }
		static bool equal(ref const Tracked a, ref const Tracked b) @nogc nothrow { return a.value == b.value; }
		static size_t contentHash(ref const Tracked t) @nogc nothrow { return cast(size_t) t.value; }
	}

	// A handle view: slots index `names`, which the test may rewrite to change a key in the caller's storage.
	private struct Names {
		alias Slot = uint;
		alias Key = const(char)[];
		const(char)[]* names;
		const(char)[] keyOf(ref const uint i) const @nogc nothrow {
			assert(i < fp.dynarray.length(names), "fp.hashtable: a handle past the names");
			return names[i];
		}
		size_t hash(const(char)[] key) const @nogc nothrow @trusted { return cast(size_t) fp.algorithms.hashBytes(cast(const(ubyte)[]) key); }
		bool equal(const(char)[] a, const(char)[] b) const @nogc nothrow { return a == b; }
	}
}


unittest {
	int* neverCreated = null;
	assert(!valid(neverCreated));
	assert(capacity(neverCreated) == 0);
	assert(!contains(Set!int(), neverCreated, 1) && find(Set!int(), neverCreated, 1) is null);
	remove(Set!int(), neverCreated, 1);
	free(neverCreated);
	assert(neverCreated is null);

	// Another kind of fat pointer is not a table, and finding that out reads only the shared 16-byte header, not this module's larger one.
	int* dynarrayHandle = fp.dynarray.create!int(4);
	assert(dynarrayHandle !is null);
	assert(!valid(dynarrayHandle) && capacity(dynarrayHandle) == 0);
	assert(find(Set!int(), dynarrayHandle, 1) is null && positionOf(Set!int(), dynarrayHandle, 1) == fp.pointer.notFound && !contains(Set!int(), dynarrayHandle, 1));
	remove(Set!int(), dynarrayHandle, 1);
	removeAtPosition(Set!int(), dynarrayHandle, 0); // a no-op, rather than a read past a header too small for this module's
	assert(occupied(dynarrayHandle).empty && clone(dynarrayHandle) is null);
	free(dynarrayHandle); // not a table, so this module leaves it for its own `free`
	assert(dynarrayHandle !is null && fp.dynarray.valid(dynarrayHandle));
	fp.dynarray.free(dynarrayHandle);
	int* heapHandle = fp.pointer.allocate!int(4);
	assert(!valid(heapHandle) && capacity(heapHandle) == 0);
	assert(find(Set!int(), heapHandle, 1) is null && !contains(Set!int(), heapHandle, 1));
	removeAtPosition(Set!int(), heapHandle, 0);
	free(heapHandle);
	assert(heapHandle !is null && fp.pointer.valid(heapHandle));
	fp.pointer.free(heapHandle);

	int* table = create!int();
	scope(exit) assert(table is null); // Scope exits run in reverse order!
	scope(exit) free(table);
	assert(table !is null);
	assert(valid(table));

	int* v = insertNew(Set!int(), table, 5);
	assert(*v == 5);
	immutable p = positionOf(Set!int(), table, 5);
	assert(p == fp.lifecycle.contentHash(5) % fp.pointer.length(table) && table[p] == 5);
	assert(find(Set!int(), table, 5) is v);
	assert(insert(Set!int(), table, 5) is v);
	const(int)* readOnly = table;
	static assert(is(typeof(find(Set!int(), readOnly, 5)) == const(int)*));

	int* six = insert(Set!int(), table, 6);
	assert(six !is v && *six == 6);

	auto set = Set!int();
	assert(rebuild(set, table, 2 * capacity(table), 0) == fp.pointer.notFound);
	assert(capacity(table) == 16);
	assert(*find(Set!int(), table, 5) == 5 && *find(Set!int(), table, 6) == 6);
	assert(find(Set!int(), table, 7) is null);

	remove(Set!int(), table, 5);
	assert(find(Set!int(), table, 5) is null);

	// Removing clears the key's neighborhood bit, so lookups in its home slot stop probing the empty slot.
	int* homes = create!int();
	assert(homes !is null);
	scope(exit) free(homes);
	assert(insert(Identity(), homes, 3) !is null && insert(Identity(), homes, 11) !is null && insert(Identity(), homes, 4) !is null);
	assert(*entryInfoAt(homes, 3) == (occupiedBit | 0b11));
	remove(Identity(), homes, 11);
	assert(*entryInfoAt(homes, 3) == (occupiedBit | 0b1));
	assert(*entryInfoAt(homes, 4) == 0b10 && entryOccupied(homes, 5)); // 4 sits in slot 5, one past its home
	remove(Identity(), homes, 4);
	assert(*entryInfoAt(homes, 4) == 0 && !entryOccupied(homes, 5));
	remove(Identity(), homes, 3);
	foreach (i; 0 .. capacity(homes))
		assert(*entryInfoAt(homes, i) == 0);

	static struct Wide { align(fp.pointer.maxAlignment) int key; }
	Wide* wides = create!Wide();
	assert(wides !is null);
	scope(exit) free(wides);
	assert(cast(size_t) wides % Wide.alignof == 0 && insert(Set!Wide(), wides, Wide(1)) !is null);

	// Struct padding is garbage, so two keys with the same fields must still be the same key.
	static struct Padded { align(fp.pointer.maxAlignment) char pad; int key; }
	Padded* padded = create!Padded();
	assert(padded !is null);
	scope(exit) free(padded);
	Padded first, second;
	core.stdc.string.memset(cast(ubyte*)&first, 0xAA, Padded.sizeof);
	core.stdc.string.memset(cast(ubyte*)&second, 0xBB, Padded.sizeof);
	first.pad = second.pad = 1;
	first.key = second.key = 2;
	Padded* stored = insert(Set!Padded(), padded, first);
	assert(stored !is null && insert(Set!Padded(), padded, second) is stored);
	assert(find(Set!Padded(), padded, second) is stored && contains(Set!Padded(), padded, second));
	remove(Set!Padded(), padded, second);
	assert(!contains(Set!Padded(), padded, first));
}

unittest {
	// With the default config the neighborhood spans the whole table, so a ninth key must grow it.
	int* table = create!int();
	assert(table !is null);
	scope(exit) free(table);
	foreach (i; 0 .. 8)
		assert(insert(Set!int(), table, i) !is null);
	assert(capacity(table) == 8);

	auto previous = fp.testing.limitAllocations();
	assert(insert(Set!int(), table, 100) is null);
	assert(!rehash(Set!int(), table, 0));
	fp.testing.restoreAllocator(previous);
	assert(capacity(table) == 8 && !contains(Set!int(), table, 100));
	foreach (i; 0 .. 8)
		assert(contains(Set!int(), table, i));

	assert(rehash(Set!int(), table, 0));
	foreach (i; 0 .. 8)
		assert(contains(Set!int(), table, i));

	// A null table is not a table, so rehashing it is a no-op rather than an assertion.
	int* nothing = null;
	assert(rehash(Set!int(), nothing, 0) && nothing is null);

	assert(*insert(Set!int(), table, 100) == 100);
	assert(capacity(table) > 8);
	foreach (i; 0 .. 8)
		assert(*find(Set!int(), table, i) == i);

	// The slots' allocation succeeds and `entryInfos`' is refused: the slots must be freed, not leaked.
	previous = fp.testing.limitAllocations(1);
	assert(create!int() is null);
	fp.testing.restoreAllocator(previous);

	// A slot count whose byte count wraps is refused before the allocator sees a wrapped, too-small request.
	static size_t requests;
	static fp.pointer.Allocator underlying;
	static void* counting(void* p, size_t size) {
		if (size > 0) ++requests;
		return underlying(p, size);
	}
	requests = 0;
	underlying = fp.pointer.allocator;
	fp.pointer.allocator = &counting;
	scope(exit) fp.pointer.allocator = underlying;
	Config huge;
	huge.baseSize = size_t.max / 4 + 2; // 4 bytes past the top
	assert(create!int(huge) is null);
	assert(requests == 0);
	int* counted = create!int(); // the slots and `entryInfos`, so the counter is live
	scope(exit) free(counted);
	assert(counted !is null && requests == 2);
}

unittest {
	// 15 wrapped to slot 0 from home 7, so slot-order reinsertion puts it at 7; 7 takes slot 0 by hopping 0 to slot 1.
	Config config;
	config.neighborhoodSize = 2;
	config.maxFailRetries = 0;
	int* wrapped = create!int(config);
	assert(wrapped !is null);
	scope(exit) free(wrapped);
	foreach (k; [7, 15, 0])
		assert(insert(Identity(), wrapped, k) !is null);

	assert(rehash(Identity(), wrapped, 0));
	assert(capacity(wrapped) == 8 && wrapped[0] == 7 && wrapped[1] == 0 && wrapped[7] == 15);
	foreach (k; [7, 15, 0])
		assert(contains(Identity(), wrapped, k));

	// Only two home slots whatever the table size, so growing never relieves the collisions and inserts genuinely fail.
	config.neighborhoodSize = 4;
	config.maxFailRetries = 1;
	int* crowded = create!int(config);
	assert(crowded !is null);
	scope(exit) free(crowded);
	foreach (k; [0, 2, 4, 6, 1])
		assert(insert(Parity(), crowded, k) !is null);
	assert(insert(Parity(), crowded, 3) is null);
	foreach (k; [0, 2, 4, 6, 1])
		assert(contains(Parity(), crowded, k));

	// A key the fresh table cannot place fails the rehash with its slot, and the table keeps its keys where they were.
	config.neighborhoodSize = 1;
	config.maxFailRetries = 0;
	int* homed = create!int(config);
	assert(homed !is null);
	scope(exit) free(homed);
	foreach (k; [0, 1, 2])
		assert(insert(Collapsible(), homed, k) !is null);
	collapseHashes = true;
	immutable stuck = rehash(Collapsible(), homed, 0);
	collapseHashes = false;
	assert(!stuck && homed[0] == 0 && homed[1] == 1 && homed[2] == 2);
	foreach (k; [0, 1, 2])
		assert(contains(Collapsible(), homed, k));
}

unittest {
	// Removing or freeing ends each stored key exactly once; growing moves keys without ending them.
	Tracked* table = create!Tracked();
	assert(table !is null);
	assert(occupied(table).empty);
	finalizeCallCount = 0;
	foreach (i; 0 .. 9)
		assert(insert(Set!Tracked(), table, Tracked(i, true)) !is null);
	assert(capacity(table) > 8 && finalizeCallCount == 0);

	remove(Set!Tracked(), table, Tracked(2));
	assert(finalizeCallCount == 1 && !contains(Set!Tracked(), table, Tracked(2)));
	remove(Set!Tracked(), table, Tracked(99));
	assert(finalizeCallCount == 1);

	bool[9] seen;
	size_t count = 0;
	foreach (t; occupied(table)) {
		seen[t.value] = true;
		count++;
	}
	assert(count == 8 && !seen[2]);

	// A key the table does not keep, because it is already there, has its lifetime ended by the call.
	assert(insert(Set!Tracked(), table, Tracked(3, true)).value == 3 && finalizeCallCount == 2);
	free(table);
	assert(finalizeCallCount == 10 && table is null);

	// ... and so does one there is no room for.
	Config tiny;
	tiny.baseSize = 1;
	Tracked* tight = create!Tracked(tiny);
	assert(tight !is null);
	finalizeCallCount = 0;
	assert(insert(Set!Tracked(), tight, Tracked(1, true)) !is null);
	auto rationed = fp.testing.limitAllocations(0);
	assert(insert(Set!Tracked(), tight, Tracked(2, true)) is null && finalizeCallCount == 1);
	assert(insertNew(Set!Tracked(), tight, Tracked(3, true)) is null && finalizeCallCount == 2);
	fp.testing.restoreAllocator(rationed);
	free(tight);
	assert(finalizeCallCount == 3);

	// Lookups take the key by reference: only `insert`'s by-value slot is a copy, and it is moved into the table.
	static size_t copyCount;
	static struct CopiedKey {
		int* data;
		this(this) @nogc nothrow { ++copyCount; }
		void finalize() @nogc nothrow { if (data !is null) ++finalizeCallCount; data = null; }
		static bool equal(ref const CopiedKey a, ref const CopiedKey b) @nogc nothrow { return a.data is b.data; }
		static size_t contentHash(ref const CopiedKey k) @nogc nothrow { return cast(size_t) k.data; }
	}
	CopiedKey* copied = create!CopiedKey();
	assert(copied !is null);
	CopiedKey key = CopiedKey(cast(int*) 1);
	copyCount = 0;
	finalizeCallCount = 0;
	assert(insert(Set!CopiedKey(), copied, key) !is null);
	assert(contains(Set!CopiedKey(), copied, key) && find(Set!CopiedKey(), copied, key) !is null);
	assert(copyCount == 1 && finalizeCallCount == 0 && key.data !is null);
	remove(Set!CopiedKey(), copied, key);
	assert(copyCount == 1 && finalizeCallCount == 1);
	free(copied);
	assert(finalizeCallCount == 1 && copied is null);
}

unittest {
	// Cloning copies slots rather than moving them, so the source keeps every one of its own.
	static struct DeepKey {
		int id;
		int* data;
		void finalize() @nogc nothrow { if (data !is null) ++finalizeCallCount; data = null; }
		void copyTo(ref DeepKey destination) @nogc nothrow { destination.id = id; destination.data = cast(int*) 1; }
		static bool equal(ref const DeepKey a, ref const DeepKey b) @nogc nothrow { return a.id == b.id; }
		static size_t contentHash(ref const DeepKey k) @nogc nothrow { return cast(size_t) k.id; }
	}
	Config config;
	config.neighborhoodSize = 2;
	DeepKey* source = create!DeepKey(config);
	assert(source !is null);
	foreach (id; 0 .. 6)
		assert(insert(Set!DeepKey(), source, DeepKey(id, cast(int*) 2)) !is null);
	finalizeCallCount = 0;
	DeepKey* twin = clone(source);
	assert(twin !is null && twin !is source && finalizeCallCount == 0);
	assert(capacity(twin) == capacity(source) && headerOf(twin).config.neighborhoodSize == 2 && validate(Set!DeepKey(), twin));
	size_t twinKeys = 0;
	foreach (k; occupied(twin)) {
		++twinKeys;
		assert(k.data == cast(int*) 1 && contains(Set!DeepKey(), twin, *k));
	}
	assert(twinKeys == 6);
	free(twin);
	assert(finalizeCallCount == 6);
	foreach (k; occupied(source)) assert(k.data == cast(int*) 2);
	free(source);
	assert(finalizeCallCount == 12 && source is null);

	// A clone whose slot copy is refused frees the fresh table, ending the slots already copied into it.
	static struct CopyAllocating {
		int id;
		int* data;
		void finalize() @nogc nothrow { if (data !is null) { fp.pointer.free(data); ++finalizeCallCount; } data = null; }
		bool copyTo(ref CopyAllocating destination) @nogc nothrow { destination.id = id; destination.data = fp.pointer.allocate!int(1); return destination.data !is null; }
		static bool equal(ref const CopyAllocating a, ref const CopyAllocating b) @nogc nothrow { return a.id == b.id; }
		static size_t contentHash(ref const CopyAllocating k) @nogc nothrow { return cast(size_t) k.id; }
	}
	CopyAllocating* copySource = create!CopyAllocating();
	assert(copySource !is null);
	foreach (id; [1, 2, 3])
		assert(insert(Set!CopyAllocating(), copySource, CopyAllocating(id, null)) !is null);
	finalizeCallCount = 0;
	auto freshPlusTwoCopies = fp.testing.limitAllocations(4); // the fresh table and its slot info, then two slots, then the third copy refused
	assert(clone(copySource) is null);
	fp.testing.restoreAllocator(freshPlusTwoCopies);
	assert(finalizeCallCount == 2);
	auto noTable = fp.testing.limitAllocations(0);
	assert(clone(copySource) is null);
	fp.testing.restoreAllocator(noTable);
	free(copySource);
	assert(finalizeCallCount == 2 && copySource is null);
}

unittest {
	// Hopscotch displacement: a default-neighborhood table is mostly full before growing, and keys stay findable through interleaved inserts and removals that move them.
	ulong* table = create!ulong();
	assert(table !is null);
	scope(exit) free(table);
	size_t slots = capacity(table);
	foreach (ulong k; 0 .. 1 << 15) {
		assert(insert(Set!ulong(), table, k * 0x9E3779B97F4A7C15) !is null);
		if (capacity(table) == slots) continue;
		assert(slots < 1024 || k >= slots * 4 / 5);
		slots = capacity(table);
	}

	enum n = 4096;
	bool[n] present;
	ulong* churn = create!ulong();
	assert(churn !is null);
	scope(exit) free(churn);
	auto random = fp.algorithms.createRandom(1);
	foreach (step; 0 .. 20 * n) {
		immutable k = fp.algorithms.randomBelow(random, n);
		if (present[k] && step % 3 == 0) {
			remove(Set!ulong(), churn, cast(ulong) k);
			present[k] = false;
		} else {
			assert(insert(Set!ulong(), churn, k) !is null);
			present[k] = true;
		}
		if (step % 512 == 0) {
			assert(validate(Set!ulong(), churn));
			foreach (size_t j; 0 .. n) assert(contains(Set!ulong(), churn, cast(ulong) j) == present[j]);
		}
	}
	foreach (size_t j; 0 .. n) assert(contains(Set!ulong(), churn, cast(ulong) j) == present[j]);
	assert(validate(Set!ulong(), churn) && validate(Set!ulong(), table) && validate(Set!ulong(), cast(ulong*) null));
	int* array = null;
	assert(fp.dynarray.pushBack(array, 1) && !validate(Set!int(), array));
	fp.dynarray.free(array);
	// A neighborhood bit naming an empty slot is caught.
	*entryInfoAt(churn, 0) ^= 1;
	assert(!validate(Set!ulong(), churn));
	*entryInfoAt(churn, 0) ^= 1;
}

unittest { // occupied yields mutable slots for a mutable table; rehash finds them again after they change
	int* table = create!int();
	scope(exit) free(table);
	foreach (i; 1 .. 4) assert(insert(Set!int(), table, i) !is null);
	foreach (key; occupied(table)) *key *= 10;
	assert(rehash(Set!int(), table, 0));
	assert(contains(Set!int(), table, 10) && contains(Set!int(), table, 20) && contains(Set!int(), table, 30) && !contains(Set!int(), table, 1));
	const(int)* view = table;
	static assert(is(typeof(occupied(view).front()) == const(int)*));

	// Keys rewritten to one value outnumber a neighborhood: a plain rehash cannot place them and leaves the table as it was; a distinct one keeps one and ends the rest.
	static size_t count(Tracked* t) {
		size_t n = 0;
		foreach (key; occupied(t)) ++n;
		return n;
	}
	Tracked* crowded = create!Tracked();
	scope(exit) free(crowded);
	immutable size_t many = 4 * Config.init.neighborhoodSize;
	foreach (i; 0 .. many) assert(insert(Set!Tracked(), crowded, Tracked(cast(int) i, true)) !is null);
	foreach (key; occupied(crowded)) key.value = 5;
	finalizeCallCount = 0;
	assert(!rehash(Set!Tracked(), crowded, 0) && count(crowded) == many && finalizeCallCount == 0);
	foreach (budget; 0 .. 16) {
		auto previous = fp.testing.limitAllocations(budget);
		immutable rehashed = rehash(Set!Tracked(), crowded, 0, true);
		fp.testing.restoreAllocator(previous);
		if (!rehashed) {
			assert(count(crowded) == many && finalizeCallCount == 0);
			continue;
		}
		assert(count(crowded) == 1 && contains(Set!Tracked(), crowded, Tracked(5)) && finalizeCallCount == many - 1 && validate(Set!Tracked(), crowded));
		break;
	}
	assert(count(crowded) == 1);
}

unittest { // a handle table: slots index names the test keeps, and lookups are by name
	const(char)[]* names = null;
	scope(exit) fp.dynarray.free(names);
	static immutable string[] words = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota", "kappa"];
	foreach (word; words) assert(fp.dynarray.pushBack(names, word));
	uint* ids = create!uint();
	assert(ids !is null);
	scope(exit) free(ids);
	foreach (uint i; 0 .. cast(uint) words.length) assert(*insert(Names(names), ids, i) == i);
	assert(capacity(ids) > 8 && validate(Names(names), ids));
	assert(*find(Names(names), ids, "gamma") == 2 && find(Names(names), ids, "omega") is null);
	assert(*insert(Names(names), ids, 2) == 2 && ids[positionOf(Names(names), ids, "gamma")] == 2);
	remove(Names(names), ids, "beta");
	assert(!contains(Names(names), ids, "beta") && contains(Names(names), ids, "alpha"));

	// Changing a name in the caller's storage leaves the table stale until a rehash.
	names[0] = "omega";
	assert(!validate(Names(names), ids) && !contains(Names(names), ids, "omega"));
	assert(rehash(Names(names), ids, 0) && validate(Names(names), ids));
	assert(*find(Names(names), ids, "omega") == 0 && !contains(Names(names), ids, "alpha"));

	// Two handles whose names became equal: a distinct rehash keeps the first in slot order.
	names[3] = "gamma";
	assert(rehash(Names(names), ids, 0, true) && validate(Names(names), ids));
	size_t gammas = 0;
	foreach (id; occupied(ids)) gammas += names[*id] == "gamma";
	assert(gammas == 1 && contains(Names(names), ids, "gamma"));
}

unittest { // seeded: random operations against an array model, for a set and a handle table, with allocations refused at random
	enum size_t keys = 64, steps = 4000;
	foreach (ulong seed; 1 .. 5) {
		auto random = fp.algorithms.createRandom(seed);
		bool[keys] inSet, inHandles;
		Config config;
		config.baseSize = 1 + fp.algorithms.randomBelow(random, 8);
		config.neighborhoodSize = 1 + fp.algorithms.randomBelow(random, maxNeighborhoodSize);
		int* set = create!int(config);
		uint* handles = create!uint(config);
		assert(set !is null && handles !is null);
		// Each key's name is two characters of its own, so names are equal exactly when keys are.
		static char[2][keys] buffers;
		const(char)[]* names = null;
		foreach (i; 0 .. keys) {
			buffers[i][0] = cast(char) ('A' + i % 26);
			buffers[i][1] = cast(char) ('0' + i / 26);
			assert(fp.dynarray.pushBack(names, cast(const(char)[]) buffers[i][]));
		}
		foreach (step; 0 .. steps) {
			immutable k = fp.algorithms.randomBelow(random, keys), operation = fp.algorithms.randomBelow(random, 4);
			immutable refuse = fp.algorithms.randomBelow(random, 8) == 0;
			auto previous = refuse ? fp.testing.limitAllocations(fp.algorithms.randomBelow(random, 2)) : fp.pointer.allocator;
			immutable setCapacity = capacity(set), handleCapacity = capacity(handles);
			if (operation < 2) {
				immutable insertedSet = insert(Set!int(), set, cast(int) k) !is null;
				immutable insertedHandle = insert(Names(names), handles, cast(uint) k) !is null;
				if (insertedSet) inSet[k] = true;
				if (insertedHandle) inHandles[k] = true;
				if (!insertedSet) assert(capacity(set) >= setCapacity && !contains(Set!int(), set, cast(int) k));
				if (!insertedHandle) assert(capacity(handles) >= handleCapacity && !contains(Names(names), handles, names[k]));
			} else if (operation == 2) {
				remove(Set!int(), set, cast(int) k);
				remove(Names(names), handles, names[k]);
				inSet[k] = inHandles[k] = false;
			} else assert(rehash(Set!int(), set, 0) || refuse);
			if (refuse) fp.testing.restoreAllocator(previous);
			if (step % 128 != 0) continue;
			assert(validate(Set!int(), set) && validate(Names(names), handles));
			foreach (j; 0 .. keys) {
				assert(contains(Set!int(), set, cast(int) j) == inSet[j]);
				assert(contains(Names(names), handles, names[j]) == inHandles[j]);
			}
		}
		free(set);
		free(handles);
		fp.dynarray.free(names);
	}
}
