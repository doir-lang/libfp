/// Algorithms over plain data, organized into `fp.algorithms.hash`, `fp.algorithms.random`, `fp.algorithms.search`, `fp.algorithms.sort`, and `fp.algorithms.diff`, plus alignment and floating-point bit helpers here.
/// Importing `fp.algorithms` re-exports all five submodules.
///
/// They share conventions.
/// Inputs are slices; pass a dynarray as `fp.dynarray.slice(array)`, except to a function that changes its size, which takes the dynarray first.
/// An order is the template parameter `less`, `(left, right) => left < right` by default.
/// A search returns an index or `fp.pointer.notFound`.
/// Output that grows is appended to a dynarray passed last by `ref`, with a `bool` result; on failure it is left as it was.
/// A hash is a `ulong`.
///
/// Comparison sorting, `isSorted` and `reverse` are `std.algorithm`'s, which work under `-betterC`; these cover what they do not.
///
/// Examples:
/// ---
/// import fp.dynarray : concatenate, free, slice;
/// assert(hashBytes("abc") != hashBytes("abd"));
/// fp.dynarray.DynamicArray!int values;
/// scope(exit) values.free();
/// int[5] input = [3, 1, 3, 2, 1];
/// assert(values.concatenate(input[]));
/// values.sortUnique;
/// assert(values.slice == [1, 2, 3]);
/// assert(values.slice.lowerBound(2) == 1);
/// assert(values.slice.findSorted(4) == fp.pointer.notFound);
/// ---
module fp.algorithms;

static import core.stdc.string;
public import fp.algorithms.diff;
public import fp.algorithms.hash;
public import fp.algorithms.random;
public import fp.algorithms.search;
public import fp.algorithms.sort;


@nogc nothrow:


/// Rounds `value` up to the nearest multiple of `alignment`, which must be nonzero; asserts that the result does not wrap.
/// It cannot fail.
///
/// Params:
///   value = Non-negative integer to round up.
///   alignment = Nonzero alignment multiple.
///
/// Returns: Smallest multiple of `alignment` greater than or equal to `value`.
///
/// Examples:
/// ---
/// assert(alignUp(0, 8) == 0);
/// assert(alignUp(1, 8) == 8);
/// assert(alignUp(8, 8) == 8);
/// assert(alignUp(9, 8) == 16);
/// ---
pragma(inline, true)
ulong alignUp(ulong value, ulong alignment) pure {
	assert(alignment > 0, "an alignment is at least 1");
	assert(value <= ulong.max - (alignment - 1), "rounding up must not wrap");

	if ((alignment & (alignment - 1)) == 0) {
		immutable mask = alignment - 1;
		return (value + mask) & ~mask;
	}
	return (value + alignment - 1) / alignment * alignment;
}

/// The raw IEEE-754 bit pattern of floating-point value `value`.
/// It cannot fail.
///
/// Params:
///   value = Floating-point value (`float` or `double`) to reinterpret.
///
/// Returns: Raw IEEE-754 unsigned integer bit pattern (`uint` or `ulong`).
///
/// Examples:
/// ---
/// assert(floatToBits(1.0f) == 0x3F80_0000U);
/// assert(floatToBits(1.0) == 0x3FF0_0000_0000_0000UL);
/// ---
pragma(inline, true)
uint floatToBits(float value) @trusted {
	uint bits = void;
	core.stdc.string.memcpy(&bits, &value, uint.sizeof);
	return bits;
}

/// Ditto
///
/// Params:
///   value = Double-precision floating-point value.
///
/// Returns: Raw 64-bit IEEE-754 bit pattern.
pragma(inline, true)
ulong floatToBits(double value) @trusted {
	ulong bits = void;
	core.stdc.string.memcpy(&bits, &value, ulong.sizeof);
	return bits;
}

/// The IEEE-754 floating-point value with raw bit pattern `bits`.
/// It cannot fail.
///
/// Params:
///   bits = Raw IEEE-754 unsigned integer bit pattern (`uint` or `ulong`).
///
/// Returns: Floating-point value (`float` or `double`) with bit pattern `bits`.
///
/// Examples:
/// ---
/// assert(floatFromBits(0x3F80_0000U) == 1.0f);
/// assert(floatFromBits(0x3FF0_0000_0000_0000UL) == 1.0);
/// ---
pragma(inline, true)
float floatFromBits(uint bits) @trusted {
	float value = void;
	core.stdc.string.memcpy(&value, &bits, float.sizeof);
	return value;
}

/// Ditto
///
/// Params:
///   bits = Raw 64-bit IEEE-754 bit pattern.
///
/// Returns: Double-precision floating-point value.
pragma(inline, true)
double floatFromBits(ulong bits) @trusted {
	double value = void;
	core.stdc.string.memcpy(&value, &bits, double.sizeof);
	return value;
}


// --- tests -------------------------------------------------------------------

@system unittest {
	assert(alignUp(0, 16) == 0, "0 is aligned to anything");
	assert(alignUp(17, 16) == 32, "a power-of-two alignment rounds up by masking");
	assert(alignUp(10, 3) == 12, "another alignment rounds up by division");
	assert(alignUp(12, 3) == 12, "an aligned value stays");
	assert(floatFromBits(floatToBits(-1.5f)) == -1.5f, "a float survives the round trip through its bits");
	assert(floatFromBits(floatToBits(-1.5)) == -1.5, "a double survives the round trip through its bits");
}
