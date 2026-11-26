/// Sorting and permutations: `sortUnique`, `radixSort`, `applyPermutation`, and `invertPermutation`.
///
/// Examples:
/// ---
/// import fp.dynarray : free, pushBack, slice;
/// fp.dynarray.DynamicArray!int values;
/// scope(exit) values.free();
/// foreach (value; [3, 1, 3, 2]) assert(values.pushBack(value));
/// values.sortUnique;
/// assert(values.slice == [1, 2, 3]);
/// ---
module fp.algorithms.sort;

static import fp.dynarray;
import fp.dynarray : size, slice, unique;
static import fp.lifecycle;
static import fp.pointer;
static import std.algorithm.sorting;
static import std.traits;
version(unittest) {
	static import fp.algorithms.random;
	import fp.dynarray : concatenate, free, pushBack;
	static import fp.testing;
}


@nogc nothrow:


// --- sorting -----------------------------------------------------------------

/// Sorts `array` in place using `less` and removes adjacent duplicates, preserving allocated capacity.
/// It cannot fail.
///
/// Params:
///   less = Strict weak ordering comparator for sorting and equivalence.
///   A = A `fp.dynarray.DynamicArray` type.
///   array = Dynamic array sorted and deduplicated in place.
///
/// Examples:
/// ---
/// import fp.dynarray : free, pushBack, slice;
/// fp.dynarray.DynamicArray!size_t lines;
/// scope(exit) lines.free();
/// foreach (line; [9, 2, 9, 4]) assert(lines.pushBack(size_t(line)));
/// lines.sortUnique;
/// assert(lines.slice == [2, 4, 9]);
/// lines.sortUnique!((left, right) => left > right);
/// assert(lines.slice == [9, 4, 2]);
/// ---
void sortUnique(alias less = (left, right) => left < right, A)(ref A array) if (std.traits.isInstanceOf!(fp.dynarray.DynamicArray, A)) {
	std.algorithm.sorting.sort!less(array.slice);
	cast(void) array.unique!((kept, element) => !less(kept, element));

	foreach (i; 1 .. array.size)
		assert(less(array[i - 1], array[i]), "each element sorts strictly after the one before, so none repeats");
}

/// The most bits `radixSort` sorts in one pass, so its counting table holds `1 << radixDigitBits` entries.
///
/// Examples:
/// ---
/// static assert(radixDigitBits <= 16);
/// ---
enum size_t radixDigitBits = 12;

/// Sorts unsigned integers in `keys` (each `< (1 << bits)`) using LSD radix sort in passes of up to `radixDigitBits` bits, skipping passes where all keys share the same digit.
/// Ping-pongs between `keys` and the equal-length scratch slice `buffer`, returning whichever slice holds the final sorted output.
/// Runs in O(n * bits / radixDigitBits) time without allocating.
///
/// Params:
///   T = Unsigned key type.
///   keys = Unsigned integer slice to sort.
///   buffer = Scratch slice of the same length as `keys`.
///   bits = Number of low bits covering every key (`key < 1 << bits`).
///
/// Returns: Slice holding the sorted keys (either `keys` or `buffer`).
///
/// Examples:
/// ---
/// ulong[5] keys = [40, 3, 17, 3, 0];
/// ulong[5] buffer;
/// auto sorted = radixSort(keys[], buffer[], 6);
/// assert(sorted == [0, 3, 3, 17, 40]);
/// ---
T[] radixSort(T)(T[] keys, T[] buffer, size_t bits) if (__traits(isUnsigned, T)) {
	assert(buffer.length == keys.length, "the buffer is as long as the keys");
	assert(bits <= T.sizeof * 8, "a key has no more bits than its type");
	foreach (key; keys)
		assert(bits == T.sizeof * 8 || (key >> bits) == 0, "every key fits in bits");

	if (bits == 0 || keys.length <= 1) return keys;
	immutable passes = (bits + radixDigitBits - 1) / radixDigitBits;
	immutable digit = (bits + passes - 1) / passes;
	assert(digit <= radixDigitBits, "a digit fits the counting table");
	assert(digit * passes >= bits, "the passes cover every bit");
	immutable size_t mask = (size_t(1) << digit) - 1;
	size_t[1 << radixDigitBits] counts;
	T[] from = keys;
	T[] to = buffer;
	foreach (pass; 0 .. passes) {
		immutable shift = pass * digit;
		fp.lifecycle.fill(counts[0 .. mask + 1], 0);
		foreach (key; from)
			++counts[(key >> shift) & mask];
		// Every key shares this digit, so the pass would only copy.
		if (counts[(from[0] >> shift) & mask] == from.length) continue;
		size_t sum = 0;
		foreach (ref slot; counts[0 .. mask + 1]) {
			immutable count = slot;
			slot = sum;
			sum += count;
		}
		foreach (key; from) {
			immutable position = (key >> shift) & mask;
			to[counts[position]] = key;
			++counts[position];
		}
		fp.lifecycle.swapInto(from, to);
	}

	foreach (i; 1 .. from.length)
		assert(from[i - 1] <= from[i], "the output is sorted");
	return from;
}


// --- permutations ------------------------------------------------------------

/// Walks the cycles of the permutation `order`, handing each transposition it needs to `swapPair`, so a caller can permute storage it alone knows how to swap.
/// `order[i]` is the index of whatever ends up at `i`, not where `i` goes.
///
/// Returns false, calling `swapPair` never, if its scratch table cannot be allocated.
///
/// Params:
///   order = Permutation where `order[i]` names the source index moving to `i`.
///   swapPair = Callback invoked with each pair of indices to swap.
///
/// Returns: True on success, or false if allocating the table of pending swaps was refused.
///
/// Examples:
/// ---
/// int[3] values = [10, 20, 30];
/// immutable size_t[3] order = [2, 0, 1];
/// void swapPair(size_t first, size_t second) @nogc nothrow {
/// 	immutable held = values[first];
/// 	values[first] = values[second];
/// 	values[second] = held;
/// }
/// assert(applyPermutation(order[], &swapPair));
/// assert(values == [30, 10, 20]);
/// ---
bool applyPermutation(const(size_t)[] order, scope void delegate(size_t, size_t) @nogc nothrow swapPair) @trusted {
	assert(order.length <= size_t.max / size_t.sizeof, "the swap table's byte count must not overflow");

	immutable count = order.length;
	if (count <= 1) return true;
	size_t* swaps = cast(size_t*) fp.pointer.allocator(null, count * size_t.sizeof);
	if (swaps is null) return false;
	scope(exit) cast(void) fp.pointer.allocator(swaps, 0);
	// Filled with `count`, which no position takes, so a repeated position shows.
	version(assert) {
		foreach (i; 0 .. count)
			swaps[i] = count;
	}
	foreach (i; 0 .. count) {
		assert(order[i] < count, "permutation entry is within bounds");
		assert(swaps[order[i]] == count, "duplicate position in permutation");
		swaps[order[i]] = i;
	}

	foreach (i; 0 .. count) {
		while (swaps[i] != i) {
			assert(swaps[i] < count, "a pending swap names a position");
			swapPair(swaps[i], i);
			immutable saved = swaps[swaps[i]];
			swaps[swaps[i]] = swaps[i];
			swaps[i] = saved;
		}
	}
	return true;
}

/// Writes the inverse of permutation `order` into `inverse`, which must be the same size: `inverse[order[i]] = i`.
/// It cannot fail.
///
/// Params:
///   order = Input permutation of `0 .. order.length`.
///   inverse = Output slice of the same length receiving `inverse[order[i]] = i`.
///
/// Examples:
/// ---
/// immutable size_t[3] order = [2, 0, 1];
/// size_t[3] inverse;
/// invertPermutation(order[], inverse[]);
/// assert(inverse == [1, 2, 0]);
/// ---
void invertPermutation(const(size_t)[] order, size_t[] inverse) {
	assert(inverse.length == order.length, "the inverse is as long as the permutation");

	immutable count = order.length;
	// Filled with `count`, which no position takes, so a repeated position shows.
	version(assert) {
		foreach (ref slot; inverse)
			slot = count;
	}
	foreach (i; 0 .. count) {
		assert(order[i] < count, "permutation entry is within bounds");
		assert(inverse[order[i]] == count, "duplicate position in permutation");
		inverse[order[i]] = i;
	}
}


// --- tests -------------------------------------------------------------------

@system unittest {
	static struct Pair { int key; int value; }
	fp.dynarray.DynamicArray!Pair pairs;
	scope(exit) pairs.free();
	Pair[5] input = [Pair(3, 0), Pair(1, 1), Pair(3, 2), Pair(2, 3), Pair(1, 4)];
	assert(pairs.concatenate(input[]), "concatenating a small array succeeds");
	pairs.sortUnique!((left, right) => left.key < right.key);
	assert(pairs.size == 3, "one pair is left per key");
	assert(pairs[0].key == 1, "the keys come out sorted");
	assert(pairs[1].key == 2, "the keys come out sorted");
	assert(pairs[2].key == 3, "the keys come out sorted");
	fp.dynarray.DynamicArray!int empty;
	empty = typeof(empty).init;
	empty.sortUnique;
	assert(empty.isNull, "sorting a null array allocates nothing");
	fp.dynarray.DynamicArray!int plain;
	scope(exit) plain.free();
	foreach (number; [3, 1, 3])
		assert(plain.pushBack(number), "pushing a small array succeeds");
	plain.sortUnique;
	assert(plain.slice == [1, 3], "the default order is ascending");

	ulong[600] keys, buffer, expected;
	auto random = fp.algorithms.random.createRandom(7);
	foreach (i, ref key; keys) {
		key = fp.algorithms.random.nextRandom(random) & ((1UL << 40) - 1);
		expected[i] = key;
	}
	std.algorithm.sorting.sort(expected[]);
	assert(radixSort(keys[], buffer[], 40) == expected[], "radix sort agrees with a comparison sort");
	ulong[3] same = [5, 5, 5];
	ulong[3] spare;
	assert(radixSort(same[], spare[], 3).ptr is same.ptr, "when every pass is skipped the keys stay where they are");
	ushort[6] narrow = [65_535, 0, 300, 7, 300, 1];
	ushort[6] narrowBuffer;
	assert(radixSort(narrow[], narrowBuffer[], 16) == [0, 1, 7, 300, 300, 65_535], "keys using every bit of their type sort");

	immutable size_t[4] order = [3, 2, 1, 0];
	int[4] values = [0, 1, 2, 3];
	assert(applyPermutation(order[], (a, b) {
		immutable held = values[a];
		values[a] = values[b];
		values[b] = held;
	}), "applying a small permutation succeeds");
	assert(values == [3, 2, 1, 0], "the permutation moved each value to its place");
	const rationed = fp.testing.limitAllocations(0);
	assert(!applyPermutation(order[], (a, b) { assert(false, "no swap is made when the table is refused"); }), "a refused table fails the permutation");
	fp.testing.restoreAllocator(rationed);

	size_t[4] inverse;
	invertPermutation(order[], inverse[]);
	assert(inverse == [3, 2, 1, 0], "a reversal is its own inverse");
}
