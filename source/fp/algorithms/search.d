/// Linear and binary searching over slices: `find`, `findIf`, `contains`, `lowerBound`, `upperBound`, and `findSorted`.
/// Searches return an index or `fp.pointer.notFound` and cannot fail.
///
/// Examples:
/// ---
/// static import fp.pointer;
/// int[5] values = [1, 3, 3, 5, 7];
/// assert(find(values[], 3) == 1);
/// assert(contains(values[], 5));
/// assert(lowerBound(values[], 3) == 1);
/// assert(findSorted(values[], 4) == fp.pointer.notFound);
/// ---
module fp.algorithms.search;

static import fp.lifecycle;
static import fp.pointer;


@nogc nothrow:


// --- linear --------------------------------------------------------------------

/// The index of the first element of `values` equal (`fp.lifecycle.equal`) to `value`, or `fp.pointer.notFound`.
/// O(n); it cannot fail.
///
/// Params:
///   T = Element type.
///   values = Slice to search sequentially.
///   value = Target element compared through `fp.lifecycle.equal`.
///
/// Returns: Index of the first matching element, or `fp.pointer.notFound`.
///
/// Examples:
/// ---
/// static import fp.pointer;
/// int[4] values = [4, 2, 7, 2];
/// assert(find(values[], 2) == 1);
/// assert(find(values[], 5) == fp.pointer.notFound);
/// ---
size_t find(T)(const(T)[] values, auto ref const T value) {
	assert(values.length < fp.pointer.allocationRefused, "slice length does not collide with sentinel values");

	foreach (i, ref element; values)
		if (fp.lifecycle.equal(element, value)) return i;
	return fp.pointer.notFound;
}

/// The index of the first element of `values` for which `predicate` returns true, or `fp.pointer.notFound`.
/// O(n); it cannot fail.
///
/// Params:
///   predicate = Unary predicate tested against each element.
///   T = Element type.
///   values = Slice to search sequentially.
///
/// Returns: Index of the first element satisfying `predicate`, or `fp.pointer.notFound`.
///
/// Examples:
/// ---
/// static import fp.pointer;
/// int[4] values = [4, 2, 7, 2];
/// assert(findIf!(value => value > 5)(values[]) == 2);
/// assert(findIf!(value => value > 9)(values[]) == fp.pointer.notFound);
/// ---
size_t findIf(alias predicate, T)(const(T)[] values) {
	assert(values.length < fp.pointer.allocationRefused, "slice length does not collide with sentinel values");

	foreach (i, ref element; values)
		if (predicate(element)) return i;
	return fp.pointer.notFound;
}

// wrapper: container vocabulary every reader knows
/// Whether `values` holds an element equal (`fp.lifecycle.equal`) to `value`.
/// O(n); it cannot fail.
///
/// Params:
///   T = Element type.
///   values = Slice to search sequentially.
///   value = Target element compared through `fp.lifecycle.equal`.
///
/// Returns: True if `values` contains an element equal to `value`.
///
/// Examples:
/// ---
/// int[3] values = [4, 2, 7];
/// assert(contains(values[], 7));
/// assert(!contains(values[], 5));
/// ---
bool contains(T)(const(T)[] values, auto ref const T value) {
	return find(values, value) != fp.pointer.notFound;
}


// --- sorted --------------------------------------------------------------------

/// The index of the first element of `sorted` for which `less(element, key)` is false, `sorted.length` if there is none: where `key` would be inserted before any equal elements to keep `sorted` in order.
/// `sorted` must be ordered by `less`.
/// O(log n); it cannot fail.
///
/// Params:
///   less = Strict weak ordering comparator `(element, key)`.
///   T = Element type.
///   K = Key type `less` compares elements with.
///   sorted = Slice already ordered by `less`.
///   key = Lookup key.
///
/// Returns: Index of the first element not ordered before `key`, or `sorted.length`.
///
/// Examples:
/// ---
/// int[5] values = [1, 3, 3, 5, 7];
/// assert(lowerBound(values[], 3) == 1);
/// assert(lowerBound(values[], 4) == 3);
/// assert(lowerBound!((left, right) => left < right)(values[], 9) == 5);
/// ---
size_t lowerBound(alias less = (left, right) => left < right, T, K)(const(T)[] sorted, auto ref const K key) {
	size_t low = 0, high = sorted.length;
	while (low < high) {
		immutable middle = low + (high - low) / 2;
		if (less(sorted[middle], key)) low = middle + 1;
		else high = middle;
	}

	assert(low == sorted.length || !less(sorted[low], key), "slice not sorted by less");
	assert(low == 0 || less(sorted[low - 1], key), "slice not sorted by less");
	return low;
}

/// The index of the first element of `sorted` for which `less(key, element)` is true, `sorted.length` if there is none: where `key` would be inserted after any equal elements to keep `sorted` in order.
/// `sorted` must be ordered by `less`, which here takes the key first.
/// O(log n); it cannot fail.
///
/// Params:
///   less = Strict weak ordering comparator `(key, element)`.
///   T = Element type.
///   K = Key type `less` compares elements with.
///   sorted = Slice already ordered by `less`.
///   key = Lookup key.
///
/// Returns: Index of the first element strictly ordered after `key`, or `sorted.length`.
///
/// Examples:
/// ---
/// int[5] values = [1, 3, 3, 5, 7];
/// assert(upperBound(values[], 3) == 3);
/// assert(upperBound(values[], 0) == 0);
/// assert(upperBound(values[], 7) == 5);
/// ---
size_t upperBound(alias less = (left, right) => left < right, T, K)(const(T)[] sorted, auto ref const K key) {
	size_t low = 0, high = sorted.length;
	while (low < high) {
		immutable middle = low + (high - low) / 2;
		if (less(key, sorted[middle])) high = middle;
		else low = middle + 1;
	}

	assert(low == sorted.length || less(key, sorted[low]), "slice not sorted by less");
	assert(low == 0 || !less(key, sorted[low - 1]), "slice not sorted by less");
	return low;
}

/// The index of the first element of `sorted` equivalent to `key` under `less` (neither orders before the other), or `fp.pointer.notFound`.
/// `sorted` must be ordered by `less`, which is called both ways round, element first and key first.
/// O(log n); it cannot fail.
///
/// Params:
///   less = Strict weak ordering comparator accepting `(element, key)` and `(key, element)`.
///   T = Element type.
///   K = Key type `less` compares elements with.
///   sorted = Slice already ordered by `less`.
///   key = Lookup key.
///
/// Returns: Index of the first element equivalent to `key`, or `fp.pointer.notFound`.
///
/// Examples:
/// ---
/// static import fp.pointer;
/// int[5] values = [1, 3, 3, 5, 7];
/// assert(findSorted(values[], 3) == 1);
/// assert(findSorted(values[], 4) == fp.pointer.notFound);
/// ---
size_t findSorted(alias less = (left, right) => left < right, T, K)(const(T)[] sorted, auto ref const K key) {
	immutable at = lowerBound!less(sorted, key);
	if (at == sorted.length) return fp.pointer.notFound;
	if (less(key, sorted[at])) return fp.pointer.notFound;
	return at;
}


// --- tests -------------------------------------------------------------------

@system unittest {
	static struct Named { const(char)[] name; }
	Named[3] named = [Named("a"), Named("b"), Named("a")];
	assert(find(named[], Named("a")) == 0, "find gives the first equal element");
	assert(find(named[], Named("c")) == fp.pointer.notFound, "find reports an absent element");
	assert(findIf!(value => value.name == "b")(named[]) == 1, "findIf gives the first element the predicate accepts");
	assert(contains(named[], Named("b")), "contains sees a present element");
	int[0] none;
	assert(find(none[], 1) == fp.pointer.notFound, "an empty slice has no element to find");
	assert(!contains(none[], 1), "an empty slice contains nothing");
	assert(findIf!(value => true)(none[]) == fp.pointer.notFound, "an empty slice has no element to accept");

	assert(lowerBound(none[], 1) == 0, "an empty slice's lower bound is 0");
	assert(upperBound(none[], 1) == 0, "an empty slice's upper bound is 0");
	assert(findSorted(none[], 1) == fp.pointer.notFound, "an empty sorted slice holds nothing");
	static struct Entry { uint name; uint index; }
	Entry[4] entries = [Entry(1, 0), Entry(2, 5), Entry(2, 7), Entry(4, 1)];
	assert(lowerBound!((left, right) => left.name < right)(entries[], 2u) == 1, "the lower bound is the first equal element");
	assert(lowerBound!((left, right) => left.name < right)(entries[], 0u) == 0, "a key below every element bounds at 0");
	assert(lowerBound!((left, right) => left.name < right)(entries[], 5u) == 4, "a key above every element bounds at the end");
	assert(upperBound!((key, element) => key < element.name)(entries[], 2u) == 3, "the upper bound is just past the last equal element");
	assert(upperBound!((key, element) => key < element.name)(entries[], 4u) == 4, "the upper bound of the last key is the end");
	int[6] repeats = [1, 1, 2, 2, 2, 9];
	foreach (key; 0 .. 11) {
		size_t below = 0, through = 0;
		foreach (value; repeats) {
			if (value < key) ++below;
			if (value <= key) ++through;
		}
		assert(lowerBound(repeats[], key) == below, "the lower bound counts the elements below the key");
		assert(upperBound(repeats[], key) == through, "the upper bound counts the elements up to the key");
		assert(findSorted(repeats[], key) == (below == through ? fp.pointer.notFound : below), "findSorted gives the first equal element or notFound");
	}
	int[3] descending = [9, 5, 1];
	assert(findSorted!((left, right) => left > right)(descending[], 5) == 1, "a reversed order finds its element");
	assert(lowerBound!((left, right) => left > right)(descending[], 6) == 1, "a reversed order bounds where the key fits");
}
