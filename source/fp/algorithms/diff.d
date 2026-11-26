/// Sequence differences: `commonSubsequence` (Myers' O(ND) diff in linear space).
///
/// Examples:
/// ---
/// static import fp.dynarray;
/// fp.dynarray.DynamicArray!(size_t[2]) pairs;
/// scope(exit) fp.dynarray.free(pairs);
/// assert(commonSubsequence("abcabba", "cbabac", 64, pairs));
/// assert(fp.dynarray.size(pairs) == 4);
/// ---
module fp.algorithms.diff;

static import fp.dynarray;
import fp.dynarray : clear, free, growToSize, pushBack, removeLast, size, slice;
static import fp.lifecycle;
version(unittest) {
	static import fp.algorithms.random;
	static import fp.testing;
}


@nogc nothrow:


/// Finds a longest common subsequence of `original` and `edited` using Myers' linear-space diff algorithm and appends matching `[i, j]` index pairs (where `original[i] == edited[j]`) to `pairs` in ascending order.
/// Common prefixes and suffixes are always matched; if the middle differs by more than roughly `maxEdits` insertions and deletions, the middle is left unmatched to bound runtime.
///
/// Returns `false` if allocation fails, leaving `pairs` unchanged.
///
/// Params:
///   original = First sequence to compare.
///   edited = Second sequence to compare.
///   maxEdits = Maximum edit budget for the Myers middle search before leaving the middle unmatched.
///   pairs = Output dynarray receiving `[i, j]` index pairs of matched elements.
///
/// Returns: True on success, or false if allocation failed leaving `pairs` unchanged.
///
/// Examples:
/// ---
/// static import fp.dynarray;
/// fp.dynarray.DynamicArray!(size_t[2]) pairs;
/// scope(exit) fp.dynarray.free(pairs);
/// assert(commonSubsequence("abcabba", "cbabac", 64, pairs));
/// assert(fp.dynarray.size(pairs) == 4); // a longest common subsequence has size 4, such as "baba"
/// ---
bool commonSubsequence(T)(const(T)[] original, const(T)[] edited, size_t maxEdits, ref fp.dynarray.DynamicArray!(size_t[2]) pairs) {
	immutable wasNull = pairs.isNull;
	immutable before = pairs.size;
	if (!align_(original, edited, 0, 0, maxEdits / 2 + 1, pairs)) {
		if (wasNull) {
			pairs.free();
		} else {
			cast(void) pairs.removeLast(pairs.size - before);
		}
		return false;
	}

	immutable found = pairs.size - before;
	assert(found <= original.length, "a common subsequence is no longer than the original");
	assert(found <= edited.length, "a common subsequence is no longer than the edited sequence");
	foreach (i; before + 1 .. pairs.size) {
		assert(pairs[i][0] > pairs[i - 1][0], "the pairs rise strictly in the original");
		assert(pairs[i][1] > pairs[i - 1][1], "the pairs rise strictly in the edited sequence");
	}
	return true;
}


// --- helpers -----------------------------------------------------------------

// How a bisection ended.
private enum Outcome : ubyte {
	pastBudget, // No crossing lies within the budget.
	found, // `inOriginal` and `inEdited` hold the crossing.
	refused, // An allocation was refused.
}

// Where an optimal path crosses from the first half of the edit to the second, if `outcome` is `Outcome.found`.
private struct Split {
	size_t inOriginal, inEdited;
	Outcome outcome;
}

// Myers' bisection of `original` and `edited`, which share no end element, within `halfBudget` steps per end.
// `forward`/`backward` hold each diagonal's furthest `inOriginal`.
private Split bisect(T)(const(T)[] original, const(T)[] edited, size_t halfBudget) @trusted {
	assert(original.length > 0, "the original has a middle to bisect");
	assert(edited.length > 0, "the edited sequence has a middle to bisect");
	assert(original[0] != edited[0], "a common first element would have been matched already");
	assert(original[$ - 1] != edited[$ - 1], "a common last element would have been matched already");

	immutable ptrdiff_t originalLength = original.length, editedLength = edited.length;
	immutable size_t maxLimit = (original.length + edited.length + 1) / 2;
	immutable ptrdiff_t limit = cast(ptrdiff_t) (maxLimit < halfBudget ? maxLimit : halfBudget);
	immutable ptrdiff_t offset = limit + 1, width = 2 * limit + 3;

	fp.dynarray.DynamicArray!ptrdiff_t forward, backward;
	scope(exit) {
		forward.free();
		backward.free();
	}
	if (forward.growToSize(width) is null || backward.growToSize(width) is null) return Split(0, 0, Outcome.refused);
	fp.lifecycle.fill(forward.slice, -1);
	fp.lifecycle.fill(backward.slice, -1);
	forward[offset + 1] = 0;
	backward[offset + 1] = 0;
	immutable delta = originalLength - editedLength;
	immutable bool odd = (delta & 1) != 0;
	ptrdiff_t forwardStart = 0, forwardEnd = 0, backwardStart = 0, backwardEnd = 0;

	foreach (edits; 0 .. limit + 1) {
		for (ptrdiff_t diagonal = -edits + forwardStart; diagonal <= edits - forwardEnd; diagonal += 2) {
			immutable at = offset + diagonal;
			immutable fromAbove = diagonal == -edits || (diagonal != edits && forward[at - 1] < forward[at + 1]);
			ptrdiff_t inOriginal = fromAbove ? forward[at + 1] : forward[at - 1] + 1;
			ptrdiff_t inEdited = inOriginal - diagonal;
			while (inOriginal < originalLength && inEdited < editedLength && original[inOriginal] == edited[inEdited]) {
				++inOriginal;
				++inEdited;
			}
			forward[at] = inOriginal;
			if (inOriginal > originalLength) {
				forwardEnd += 2;
			} else if (inEdited > editedLength) {
				forwardStart += 2;
			} else if (odd) {
				immutable other = offset + delta - diagonal;
				immutable overlaps = other >= 0 && other < width && backward[other] != -1 && inOriginal >= originalLength - backward[other];
				if (overlaps) return Split(cast(size_t) inOriginal, cast(size_t) inEdited, Outcome.found);
			}
		}
		for (ptrdiff_t diagonal = -edits + backwardStart; diagonal <= edits - backwardEnd; diagonal += 2) {
			immutable at = offset + diagonal;
			immutable fromAbove = diagonal == -edits || (diagonal != edits && backward[at - 1] < backward[at + 1]);
			ptrdiff_t inOriginal = fromAbove ? backward[at + 1] : backward[at - 1] + 1;
			ptrdiff_t inEdited = inOriginal - diagonal;
			while (inOriginal < originalLength && inEdited < editedLength && original[originalLength - inOriginal - 1] == edited[editedLength - inEdited - 1]) {
				++inOriginal;
				++inEdited;
			}
			backward[at] = inOriginal;
			if (inOriginal > originalLength) {
				backwardEnd += 2;
			} else if (inEdited > editedLength) {
				backwardStart += 2;
			} else if (!odd) {
				immutable other = offset + delta - diagonal;
				if (other < 0 || other >= width || forward[other] == -1) continue;
				immutable forwardInOriginal = forward[other];
				immutable forwardInEdited = offset + forwardInOriginal - other;
				if (forwardInOriginal >= originalLength - inOriginal) return Split(cast(size_t) forwardInOriginal, cast(size_t) forwardInEdited, Outcome.found);
			}
		}
	}
	return Split(0, 0, Outcome.pastBudget);
}

// How deep `align_` can go: each split halves the edits left, and two sequences differ by fewer edits than a `size_t` can count twice over.
private enum size_t maxAlignDepth = 8 * size_t.sizeof + 2;

// bounded: maxAlignDepth
// Appends the common pairs of `original` and `edited`, offset by `originalStart` and `editedStart`.
// False on refusal, leaving partial `pairs` for `commonSubsequence` to trim.
private bool align_(T)(const(T)[] original, const(T)[] edited, size_t originalStart, size_t editedStart, size_t halfBudget, ref fp.dynarray.DynamicArray!(size_t[2]) pairs, size_t depth = 0) {
	assert(depth <= maxAlignDepth, "the recursion stays within maxAlignDepth");

	size_t prefix = 0;
	while (prefix < original.length && prefix < edited.length && original[prefix] == edited[prefix]) {
		if (!pairs.pushBack(cast(size_t[2]) [originalStart + prefix, editedStart + prefix])) return false;
		++prefix;
	}
	size_t suffix = 0;
	while (suffix < original.length - prefix && suffix < edited.length - prefix && original[$ - 1 - suffix] == edited[$ - 1 - suffix])
		++suffix;

	const originalMiddle = original[prefix .. $ - suffix];
	const editedMiddle = edited[prefix .. $ - suffix];
	if (originalMiddle.length != 0 && editedMiddle.length != 0) {
		immutable split = bisect(originalMiddle, editedMiddle, halfBudget);
		if (split.outcome == Outcome.refused) return false;
		if (split.outcome == Outcome.found) {
			assert(split.inOriginal <= originalMiddle.length, "the crossing lies within the original's middle");
			assert(split.inEdited <= editedMiddle.length, "the crossing lies within the edited sequence's middle");
			immutable firstHalf = align_(originalMiddle[0 .. split.inOriginal], editedMiddle[0 .. split.inEdited], originalStart + prefix, editedStart + prefix, halfBudget, pairs, depth + 1);
			if (!firstHalf) return false;
			immutable secondHalf = align_(originalMiddle[split.inOriginal .. $], editedMiddle[split.inEdited .. $], originalStart + prefix + split.inOriginal, editedStart + prefix + split.inEdited, halfBudget, pairs, depth + 1);
			if (!secondHalf) return false;
		}
	}

	foreach (offset; 0 .. suffix) {
		immutable size_t[2] pair = [originalStart + original.length - suffix + offset, editedStart + edited.length - suffix + offset];
		if (!pairs.pushBack(pair)) return false;
	}
	return true;
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	// Whether `pairs` is a common subsequence of `original` and `edited`, strictly increasing in both.
	private bool isCommon(T)(const(T)[] original, const(T)[] edited, const(size_t[2])[] pairs) {
		foreach (i, pair; pairs) {
			if (pair[0] >= original.length || pair[1] >= edited.length) return false;
			if (original[pair[0]] != edited[pair[1]]) return false;
			if (i > 0 && (pair[0] <= pairs[i - 1][0] || pair[1] <= pairs[i - 1][1])) return false;
		}
		return true;
	}

	// The size of a longest common subsequence, by the quadratic dynamic program, for inputs up to 32 long.
	private size_t longestCommonSize(T)(const(T)[] original, const(T)[] edited) {
		size_t[33][33] table;
		foreach (row; 0 .. original.length + 1) {
			foreach (column; 0 .. edited.length + 1)
				table[row][column] = 0;
		}
		foreach (row; 1 .. original.length + 1) {
			foreach (column; 1 .. edited.length + 1) {
				if (original[row - 1] == edited[column - 1]) {
					table[row][column] = table[row - 1][column - 1] + 1;
					continue;
				}
				immutable above = table[row - 1][column];
				immutable left = table[row][column - 1];
				table[row][column] = above > left ? above : left;
			}
		}
		return table[original.length][edited.length];
	}
}

@system unittest {
	auto random = fp.algorithms.random.createRandom(3);
	foreach (round; 0 .. 400) {
		ubyte[32] original, edited;
		immutable originalLength = fp.algorithms.random.randomBelow(random, 33);
		immutable editedLength = fp.algorithms.random.randomBelow(random, 33);
		foreach (i; 0 .. originalLength)
			original[i] = cast(ubyte) fp.algorithms.random.randomBelow(random, 4);
		foreach (i; 0 .. editedLength)
			edited[i] = cast(ubyte) fp.algorithms.random.randomBelow(random, 4);
		fp.dynarray.DynamicArray!(size_t[2]) pairs;
		scope(exit) pairs.free();
		assert(commonSubsequence(original[0 .. originalLength], edited[0 .. editedLength], 1000, pairs), "a diff with allocation allowed succeeds");
		assert(isCommon(original[0 .. originalLength], edited[0 .. editedLength], pairs.slice), "the pairs form a common subsequence");
		assert(pairs.size == longestCommonSize(original[0 .. originalLength], edited[0 .. editedLength]), "the subsequence is a longest one");
	}

	fp.dynarray.DynamicArray!(size_t[2]) pairs;
	scope(exit) pairs.free();
	immutable int[3] some = [1, 2, 3];
	assert(commonSubsequence(some[0 .. 0], some[], 8, pairs), "a diff against nothing succeeds");
	assert(pairs.size == 0, "nothing has nothing in common");
	immutable size_t[2][3] diagonal = [[0, 0], [1, 1], [2, 2]];
	assert(commonSubsequence(some[], some[], 0, pairs), "a diff of a sequence with itself succeeds");
	assert(pairs.slice == diagonal[], "a sequence matches itself element by element");

	// Past the budget, only the common ends are matched.
	pairs.clear();
	int[200] left, right;
	foreach (i; 0 .. 200) {
		left[i] = i % 2 ? i : -1;
		right[i] = i % 2 ? -i : i;
	}
	left[0] = 7;
	right[0] = 7;
	left[199] = 9;
	right[199] = 9;
	assert(commonSubsequence(left[], right[], 4, pairs), "a diff past its budget still succeeds");
	immutable size_t[2][2] ends = [[0, 0], [199, 199]];
	assert(pairs.slice == ends[], "past the budget only the common ends match");

	foreach (budget; 0 .. 8) {
		fp.dynarray.DynamicArray!(size_t[2]) rationedPairs;
		scope(exit) rationedPairs.free();
		const rationed = fp.testing.limitAllocations(budget);
		immutable done = commonSubsequence("xaby", "xbay", 16, rationedPairs);
		fp.testing.restoreAllocator(rationed);
		if (!done) {
			assert(rationedPairs.isNull, "a refused diff leaves a null array null");
			continue;
		}
		assert(rationedPairs.size == 3, "a granted diff finds the three common elements");
	}
	// A refusal leaves pairs already held in place, and none of the new ones.
	foreach (budget; 0 .. 8) {
		fp.dynarray.DynamicArray!(size_t[2]) held;
		scope(exit) held.free();
		assert(held.pushBack(cast(size_t[2]) [7, 7]), "pushing a pair succeeds");
		const rationed = fp.testing.limitAllocations(budget);
		immutable done = commonSubsequence("xabyxabyxaby", "xbayxbayxbay", 16, held);
		fp.testing.restoreAllocator(rationed);
		if (done) continue;
		assert(held.size == 1, "a refused diff keeps only the pairs held before");
		assert(held[0] == [7, 7], "a refused diff keeps the held pair as it was");
	}
}
