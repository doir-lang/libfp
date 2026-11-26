/// Persistent, reference-counted text rope for editors and compilers.
/// Each `Rope` is an immutable text snapshot that shares untouched leaf chunks (up to `maxLeaf` bytes each) with previous versions, giving O(log n) edits, O(log n) line/offset lookups, and O(1) snapshot sharing via `share`.
/// Every owner must release its handle with `free`.
///
/// Examples:
/// ---
/// auto original = create("x : T\ny : T\n").get;
/// scope(exit) original.free();
/// auto edited = original.edit(6, 7, "z").get;
/// scope(exit) edited.free();
/// assert(original.equalAt(6, "y"));
/// assert(edited.equalAt(6, "z"));
/// assert(edited.lineOf(6) == 1);
/// assert(edited.lineStart(1) == 6);
/// ---
module fp.rope;

static import core.stdc.string;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
static import fp.tree;
static import std.typecons;
version(unittest) static import fp.testing;

@nogc nothrow:


// --- types and layout --------------------------------------------------------

/// The most bytes a leaf holds.
/// An edit copies the leaves it touches, and a line lookup scans one leaf, so this bounds both.
///
/// Examples:
/// ---
/// static assert(maxLeaf > 0);
/// ---
enum size_t maxLeaf = 4096;

/// The most levels of nodes a version has above its leaves.
/// A version is balanced, so one holding every byte a 64-bit address space has is shallower than this, and every walk of the tree is at most this deep.
///
/// Examples:
/// ---
/// static assert(maxHeight > 64);
/// ---
enum uint maxHeight = 96;

/// One version of a text, released with `free`.
/// Copying it does not make another owner; `share` does.
/// A container holding ropes (`fp.lifecycle`) frees each it drops and shares each it copies.
struct Rope {
	Node* root = null; /// Root node of this rope version, or null when empty.

	// wrapper: fp.lifecycle hook that names `free` for this handle
	/// `fp.lifecycle` hooks: `finalize` and `copyTo`.
	/// `copyTo` releases what `destination` held and shares this version into it; a `destination` already holding this version, including this handle itself, is left as it is.
	///
	/// Examples:
	/// ---
	/// auto source = create("hi").get;
	/// Rope destination;
	/// source.copyTo(destination);
	/// source.finalize();
	/// assert(equalAt(destination, 0, "hi"));
	/// destination.finalize();
	/// ---
	void finalize() @nogc nothrow { fp.rope.free(this); }

	/// Ditto
	///
	/// Params:
	///   destination = Destination rope.
	void copyTo(ref Rope destination) @nogc nothrow {
		// A destination holding this version already is its copy, whether it is this handle or another owner.
		if (destination.root is root) return;
		retain(root);
		fp.rope.free(destination);
		destination.root = root;
	}
}


// --- versions ----------------------------------------------------------------

/// A new version holding a copy of `bytes`.
///
/// Returns null if allocation is refused, having allocated nothing that outlives the call.
///
/// Params:
///   bytes = Initial UTF-8/byte text copied into the new rope.
///
/// Returns: New `Rope` version, or an empty `Nullable` on allocation refusal.
///
/// Examples:
/// ---
/// auto rope = create("abc").get;
/// scope(exit) free(rope);
/// assert(size(rope) == 3);
/// ---
std.typecons.Nullable!Rope create(const(char)[] bytes) {
	assert(bytes.ptr !is null || bytes.length == 0, "non-empty byte slice has a non-null pointer");

	auto root = build(bytes, leafCount(bytes.length));
	if (root.isNull) return typeof(return).init;

	assert(validateInvariants(Rope(root.get)), "the new version holds every invariant");
	assert(size(Rope(root.get)) == bytes.length, "the new version holds every byte");
	return typeof(return)(Rope(root.get));
}

/// Another owner of `rope`'s version, which the caller `free`s.
/// It cannot fail.
///
/// Params:
///   rope = Rope version to retain another reference to.
///
/// Returns: Shared `Rope` handle that the caller must release with `free`.
///
/// Examples:
/// ---
/// auto original = create("abc").get;
/// auto shared_ = share(original);
/// free(original);
/// assert(equalAt(shared_, 0, "abc"));
/// free(shared_);
/// ---
Rope share(const Rope rope) @trusted {
	assert(rootValid(rope), "rope root node is valid");

	immutable before = rope.root is null ? 0 : rope.root.refs;
	retain(cast(Node*) rope.root);

	assert(rope.root is null || rope.root.refs == before + 1, "sharing adds exactly one owner");
	return Rope(cast(Node*) rope.root);
}

/// Releases `rope`'s version, leaving `rope` empty.
/// Leaves that other versions share stay alive with them.
///
/// Params:
///   rope = Rope handle to release (set to empty).
///
/// Examples:
/// ---
/// auto rope = create("abc").get;
/// free(rope);
/// assert(size(rope) == 0);
/// ---
void free(ref Rope rope) {
	assert(rootValid(rope), "rope root node is valid");

	release(rope.root);
	rope.root = null;
}

/// A new version: `from` with bytes `start` to `end` replaced by `replacement`.
/// `from` is unchanged and shares every leaf the edit does not touch with the result.
/// `start <= end <= size(from)`.
///
/// Returns null if allocation is refused, leaving `from` as it was.
///
/// Params:
///   from = Base rope version left unchanged by the edit.
///   start = Starting byte offset of the replaced range (`<= end`).
///   end = Exclusive ending byte offset of the replaced range (`<= size(from)`).
///   replacement = Bytes inserted in place of `from[start .. end]`.
///
/// Returns: New `Rope` version, or an empty `Nullable` on overflow or allocation refusal.
///
/// Examples:
/// ---
/// auto original = create("hello").get;
/// scope(exit) original.free();
/// auto edited = original.edit(1, 5, "i").get;
/// scope(exit) edited.free();
/// assert(edited.size == 2);
/// assert(edited.equalAt(0, "hi"));
/// ---
std.typecons.Nullable!Rope edit(const Rope from, size_t start, size_t end, const(char)[] replacement) @trusted {
	assert(rootValid(from), "source rope root node is valid");
	assert(replacement.ptr !is null || replacement.length == 0, "a non-empty replacement has a non-null pointer");
	assert(start <= end, "start offset does not exceed end offset");
	assert(end <= size(from), "index or range is within container bounds");

	Node* root = cast(Node*) from.root;
	immutable total = root is null ? 0 : root.size;
	immutable range = editedRange(from, start, end, replacement.length);
	immutable low = range.start;
	immutable high = range.start + range.size;

	// The middle is the kept bytes on both sides of the replaced range, within the leaves it widened to, plus the replacement.
	immutable kept = (start - low) + (high - end);
	if (replacement.length > size_t.max - kept) return typeof(return).init;
	immutable middle = kept + replacement.length;
	// A small edit spans a leaf and maybe its neighbour, so its bytes fit the stack; a longer one goes to the heap.
	immutable fitsStack = middle <= 2 * maxLeaf;
	mixin fp.pointer.allocateOnStack!(char, "small", "fitsStack ? middle : 0");
	char* large = null;
	scope(exit) if (large !is null) cast(void) fp.pointer.allocator(large, 0);
	if (!fitsStack) {
		large = cast(char*) fp.pointer.allocator(null, middle);
		if (large is null) return typeof(return).init;
	}
	char* scratch = fitsStack ? small : large;
	copyNodeRange(root, low, start, scratch);
	fp.lifecycle.copy(scratch[start - low .. start - low + replacement.length], replacement);
	copyNodeRange(root, end, high, scratch + (start - low) + replacement.length);

	auto spliced = splice(root, low, high, scratch[0 .. middle]);
	if (spliced.isNull) return typeof(return).init;

	assert(validateInvariants(Rope(spliced.get)), "the edited version holds every invariant");
	assert(size(Rope(spliced.get)) == total - (end - start) + replacement.length, "the edit changed the size by the replacement's difference");
	return typeof(return)(Rope(spliced.get));
}

/// Whether every invariant of `rope`'s tree holds: it is balanced and no deeper than `maxHeight`, each node's size and line count are the sums of its children's, and each leaf holds at most `maxLeaf` bytes and counts its own line breaks.
/// It reads every byte; this module asserts it of each version it makes, which only debug and test builds check.
///
/// Params:
///   rope = Rope version to validate.
///
/// Returns: True if all AVL balance, height, size, line-count, and CRLF invariants hold.
///
/// Examples:
/// ---
/// auto rope = create("a\nb").get;
/// scope(exit) free(rope);
/// assert(validateInvariants(rope));
/// assert(validateInvariants(Rope.init));
/// ---
bool validateInvariants(const Rope rope) @trusted {
	if (rope.root is null) return true;
	auto walk = fp.tree.walk(NodeTree(), cast(Node*) rope.root);
	bool previousEndedWithCarriageReturn = false;
	foreach (step; walk) {
		if (step.event != fp.tree.Event.enter) continue;
		if (!validNode(step.index)) return false;
		if (step.index.left !is null) continue;
		const(char)* bytes = bytesOf(step.index);
		if (previousEndedWithCarriageReturn && bytes[0] == '\n') return false;
		previousEndedWithCarriageReturn = bytes[step.index.size - 1] == '\r';
	}
	return walk.status == fp.tree.Status.ok;
}


// --- queries -----------------------------------------------------------------

/// The number of bytes in `rope`.
///
/// Params:
///   rope = Rope version to query.
///
/// Returns: Total number of bytes in `rope`.
///
/// Examples:
/// ---
/// assert(size(Rope.init) == 0);
/// ---
size_t size(const Rope rope) {
	assert(rootValid(rope), "rope root node is valid");

	return rope.root is null ? 0 : rope.root.size;
}

/// The number of line breaks (`\n`, `\r\n` or lone `\r`) in `rope`, one less than its number of lines.
///
/// Params:
///   rope = Rope version to query.
///
/// Returns: Total number of line breaks (`\n`, `\r\n`, or lone `\r`) in `rope`.
///
/// Examples:
/// ---
/// auto rope = create("a\nb\n").get;
/// scope(exit) free(rope);
/// assert(lineBreakCount(rope) == 2);
/// ---
size_t lineBreakCount(const Rope rope) {
	assert(rootValid(rope), "rope root node is valid");

	return rope.root is null ? 0 : rope.root.newlines;
}

/// The 0-based line byte `at` lies on: the number of newlines before it.
/// `at` may be `size(rope)`.
///
/// Params:
///   rope = Rope version to query.
///   at = Byte offset whose line is wanted (`<= size(rope)`).
///
/// Returns: Zero-based line number containing byte offset `at`.
///
/// Examples:
/// ---
/// auto rope = create("a\nbc\n").get;
/// scope(exit) free(rope);
/// assert(lineOf(rope, 0) == 0);
/// assert(lineOf(rope, 2) == 1);
/// assert(lineOf(rope, 5) == 2);
/// ---
size_t lineOf(const Rope rope, size_t at) @trusted {
	assert(rootValid(rope), "rope root node is valid");
	assert(at <= size(rope), "index or range is within container bounds");

	if (rope.root is null) return 0;
	Node* node = cast(Node*) rope.root;
	size_t line = 0;
	size_t depth = 0;
	while (node.left !is null) {
		assert(nodeHeaderValid(node), "every node on the way down is well-formed");
		assert(depth < maxHeight, "a descent is no deeper than maxHeight");
		++depth;
		if (at < node.left.size) {
			node = node.left;
			continue;
		}
		line += node.left.newlines;
		at -= node.left.size;
		node = node.right;
	}
	assert(nodeHeaderValid(node), "the leaf reached is well-formed");
	assert(at <= node.size, "the offset lies within the leaf reached");
	const(char)[] bytes = bytesOf(node)[0 .. node.size];
	for (size_t i = 0; i < at; ++i)
		if (fp.string.breaksLine(bytes, i)) ++line;

	assert(line <= lineBreakCount(rope), "a line number is at most the break count");
	return line;
}

/// The byte offset where 0-based line `line` starts.
///
/// Returns `fp.pointer.notFound` if `rope` has fewer lines.
///
/// Params:
///   rope = Rope version to query.
///   line = Zero-based line number.
///
/// Returns: Starting byte offset of `line`, or `fp.pointer.notFound` if out of range.
///
/// Examples:
/// ---
/// static import fp.pointer;
/// auto rope = create("a\nbc\n").get;
/// scope(exit) free(rope);
/// assert(lineStart(rope, 0) == 0);
/// assert(lineStart(rope, 1) == 2);
/// assert(lineStart(rope, 2) == 5);
/// assert(lineStart(rope, 3) == fp.pointer.notFound);
/// ---
size_t lineStart(const Rope rope, size_t line) @trusted {
	assert(rootValid(rope), "rope root node is valid");

	if (line == 0) return 0;
	if (line > lineBreakCount(rope)) return fp.pointer.notFound;
	Node* node = cast(Node*) rope.root;
	size_t base = 0;
	size_t depth = 0;
	while (node.left !is null) {
		assert(nodeHeaderValid(node), "every node on the way down is well-formed");
		assert(depth < maxHeight, "a descent is no deeper than maxHeight");
		++depth;
		if (line <= node.left.newlines) {
			node = node.left;
			continue;
		}
		line -= node.left.newlines;
		base += node.left.size;
		node = node.right;
	}
	immutable start = base + breakEnd(node, line);

	assert(start <= size(rope), "a line starts within the rope or at its end");
	return start;
}

/// Where the line holding byte `start` of `rope` ends, as `fp.string.lineEnd` finds it in a flat string: the offset of the line break after `start`, the `\r` of a `\r\n`, or `size(rope)` if none follows.
/// `start` may be `size(rope)`.
/// O(log n); it cannot fail.
///
/// Params:
///   rope = Rope version to query.
///   start = Byte offset within the target line (`<= size(rope)`).
///
/// Returns: Byte offset of the line break ending that line, or `size(rope)`.
///
/// Examples:
/// ---
/// auto rope = create("ab\r\ncd\ne").get;
/// scope(exit) free(rope);
/// assert(lineEnd(rope, 0) == 2);
/// assert(lineEnd(rope, 2) == 2);
/// assert(lineEnd(rope, 4) == 6);
/// assert(lineEnd(rope, 7) == 8);
/// assert(lineEnd(rope, 8) == 8);
/// ---
size_t lineEnd(const Rope rope, size_t start) {
	assert(rootValid(rope), "rope root node is valid");
	assert(start <= size(rope), "index or range is within container bounds");

	immutable next = lineStart(rope, lineOf(rope, start) + 1);
	if (next == fp.pointer.notFound) return size(rope);
	assert(next > start, "the next line starts after start");
	immutable crlf = next >= 2 && equalAt(rope, next - 2, "\r\n");
	immutable end = crlf ? next - 2 : next - 1;

	assert(end >= start, "the line ends no earlier than start");
	assert(end <= size(rope), "end offset is within rope length");
	return end;
}

/// Copies bytes `start` to `end` of `rope` into `out_`, which must hold `end - start` bytes.
/// It cannot fail.
///
/// Params:
///   rope = Rope version to read from.
///   start = Starting byte offset (`<= end`).
///   end = Exclusive ending byte offset (`<= size(rope)`).
///   out_ = Output buffer.
///
/// Examples:
/// ---
/// auto rope = create("hello").get;
/// scope(exit) free(rope);
/// char[3] buffer;
/// copy(rope, 1, 4, buffer[]);
/// assert(buffer[] == "ell");
/// ---
void copy(const Rope rope, size_t start, size_t end, char[] out_) @trusted {
	assert(rootValid(rope), "rope root node is valid");
	assert(start <= end, "start offset does not exceed end offset");
	assert(end <= size(rope), "end offset is within rope length");
	assert(out_.length >= end - start, "the output holds the whole range");
	assert(out_.ptr !is null || start == end, "a non-empty output has a non-null pointer");

	copyNodeRange(cast(Node*) rope.root, start, end, out_.ptr);
}

/// Whether `rope`'s bytes from `start` are `expected`; false if `rope` ends first.
///
/// Params:
///   rope = Rope version to compare against.
///   start = Byte offset in `rope` where comparison starts.
///   expected = Byte slice to match at `start`.
///
/// Returns: True if `rope` contains `expected` starting at `start`.
///
/// Examples:
/// ---
/// auto rope = create("hello").get;
/// scope(exit) free(rope);
/// assert(equalAt(rope, 1, "ell"));
/// assert(!equalAt(rope, 3, "lol"));
/// ---
bool equalAt(const Rope rope, size_t start, const(char)[] expected) @trusted {
	assert(rootValid(rope), "rope root node is valid");
	assert(expected.ptr !is null || expected.length == 0, "a non-empty slice has a non-null pointer");

	if (start > size(rope) || expected.length > size(rope) - start) return false;
	return equalRange(cast(Node*) rope.root, start, expected);
}

/// Whether `rope` holds exactly the bytes of `expected`.
///
/// Params:
///   rope = Rope version to compare.
///   expected = Byte slice to compare against.
///
/// Returns: True if `rope` has the exact same bytes as `expected`.
///
/// Examples:
/// ---
/// auto rope = create("hello").get;
/// scope(exit) free(rope);
/// assert(equal(rope, "hello"));
/// assert(!equal(rope, "hell"));
/// assert(!equal(rope, "hello!"));
/// assert(equal(Rope.init, ""));
/// ---
bool equal(const Rope rope, const(char)[] expected) {
	assert(rootValid(rope), "rope root node is valid");
	assert(expected.ptr !is null || expected.length == 0, "a non-empty slice has a non-null pointer");

	return size(rope) == expected.length && equalAt(rope, 0, expected);
}

/// Bytes `start` to `end` of `rope` as a new `fp.string.String`, empty for an empty range; `start` and `end` must lie within `rope`, `start` first.
/// Free the result with `fp.string.free`.
///
/// Returns an empty `Nullable` if the string could not be allocated.
///
/// Params:
///   rope = Rope version to materialize a slice from.
///   start = Starting byte offset (`<= end`).
///   end = Exclusive ending byte offset (`<= size(rope)`).
///
/// Returns: New `fp.string.String` holding bytes `start .. end`, or an empty `Nullable` on refusal.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto rope = create("hello").get;
/// scope(exit) free(rope);
/// auto middle = text(rope, 1, 4).get;
/// scope(exit) fp.string.free(middle);
/// assert(fp.string.equal(middle, "ell"));
/// assert(text(rope, 2, 2).get.isNull);
/// ---
std.typecons.Nullable!(fp.string.String) text(const Rope rope, size_t start, size_t end) @trusted {
	assert(rootValid(rope), "rope root node is valid");
	assert(start <= end, "start offset does not exceed end offset");
	assert(end <= size(rope), "end offset is within rope length");

	if (end == start) return typeof(return)(fp.string.String.init);
	fp.dynarray.DynamicArray!char out_;
	if (fp.dynarray.growToSize(out_, end - start) is null) return typeof(return).init;
	copyNodeRange(cast(Node*) rope.root, start, end, out_.ptr);
	out_.ptr[end - start] = '\0';

	assert(fp.string.validateInvariants(fp.string.String(out_.ptr)), "the copy is a well-formed string");
	assert(fp.string.size(fp.string.String(out_.ptr)) == end - start, "the copy holds the whole range");
	return typeof(return)(fp.string.String(out_.ptr));
}


// --- helpers -----------------------------------------------------------------

// A leaf has no children and its bytes follow the node; an internal node has both children.
// Nodes are immutable once built.
private struct Node {
	Node* left, right;
	size_t size;
	size_t newlines;
	uint refs;
	uint height;
}

// The start and size of a leaf, or of a run of leaves.
private struct Leaf {
	size_t start;
	size_t size;
}

// The whole leaves an edit of `start .. end` takes in `from`.
// A neighbour joins to avoid a small leaf or a split `\r\n`.
private Leaf editedRange(const Rope from, size_t start, size_t end, size_t replacementSize) @trusted {
	Node* root = cast(Node*) from.root;
	immutable total = root is null ? 0 : root.size;
	size_t low = start;
	size_t high = end;
	if (start < total) low = leafAround(root, start).start;
	if (end > 0 && end < total) {
		immutable last = leafAround(root, end - 1);
		high = last.start + last.size;
	} else if (end == 0 && total > 0) {
		high = leafAround(root, 0).size;
	}

	immutable smallResult = replacementSize < maxLeaf / 2 && (high - low) - (end - start) < maxLeaf / 2 - replacementSize;
	if (smallResult && low > 0) low = leafAround(root, low - 1).start;
	if (smallResult && high < total) high = endOf(leafAround(root, high));
	if (low > 0 && equalAt(from, low - 1, "\r")) low = leafAround(root, low - 1).start;
	if (high < total && equalAt(from, high, "\n")) high = endOf(leafAround(root, high));

	assert(low <= start, "the range widens only to the left of start");
	assert(high >= end, "the range widens only to the right of end");
	return Leaf(low, high - low);
}

private size_t endOf(Leaf leaf) {
	return leaf.start + leaf.size;
}

// The number of leaves `length` bytes take when cut at `maxLeaf`.
private size_t leafCount(size_t length) {
	return length / maxLeaf + (length % maxLeaf != 0);
}

private char* bytesOf(Node* leaf) @trusted {
	assert(leaf !is null, "a leaf must exist");
	assert(leaf.left is null, "only a leaf holds bytes");
	assert(leaf.right is null, "only a leaf holds bytes");

	return cast(char*) (leaf + 1);
}

// The offset in leaf `node` just past its `line`th line break, which it must hold.
private size_t breakEnd(Node* node, size_t line) @trusted {
	assert(nodeHeaderValid(node), "the leaf is well-formed");
	assert(line > 0, "line 0 starts before every break");
	assert(line <= node.newlines, "the leaf holds the wanted break");

	const(char)[] bytes = bytesOf(node)[0 .. node.size];
	size_t breaksSeen = 0;
	foreach (i; 0 .. node.size) {
		if (!fp.string.breaksLine(bytes, i)) continue;
		++breaksSeen;
		if (breaksSeen == line) return i + 1;
	}
	assert(0, "a leaf counts its own line breaks, so the wanted one is there");
}

private void retain(Node* node) {
	if (node is null) return;
	assert(node.refs > 0, "only a live node is shared");
	assert(node.refs < uint.max, "the owner count must not wrap");

	++node.refs;
}

// bounded: maxHeight
private void release(Node* node) @trusted {
	if (node is null) return;
	assert(node.refs > 0, "only a live node is released");
	assert(node.height <= maxHeight, "no node is taller than maxHeight");

	--node.refs;
	if (node.refs > 0) return;
	release(node.left);
	release(node.right);
	cast(void) fp.pointer.allocator(node, 0);
}

// A new leaf holding `bytes`, or null on refusal.
private Node* leaf(const(char)[] bytes) @trusted {
	assert(bytes.length > 0, "a leaf holds at least one byte");
	assert(bytes.length <= maxLeaf, "a leaf holds at most maxLeaf bytes");

	Node* made = cast(Node*) fp.pointer.allocator(null, Node.sizeof + bytes.length);
	if (made is null) return null;
	*made = Node(null, null, bytes.length, 0, 1, 0);
	fp.lifecycle.copy(bytesOf(made)[0 .. bytes.length], bytes);
	for (size_t i = 0; i < bytes.length; ++i)
		if (fp.string.breaksLine(bytes, i)) ++made.newlines;

	assert(nodeHeaderValid(made), "a new leaf is well-formed");
	return made;
}

// Consumes `left` and `right`, which must be non-empty; empty, having released both, on refusal.
private std.typecons.Nullable!(Node*) node(Node* left, Node* right) @trusted {
	assert(nodeHeaderValid(left), "the left child is well-formed");
	assert(nodeHeaderValid(right), "the right child is well-formed");

	Node* made = cast(Node*) fp.pointer.allocator(null, Node.sizeof);
	if (made is null) {
		release(left);
		release(right);
		return typeof(return).init;
	}
	immutable childHeight = left.height > right.height ? left.height : right.height;
	*made = Node(left, right, left.size + right.size, left.newlines + right.newlines, 1, childHeight + 1);

	assert(nodeHeaderValid(made), "a new node is well-formed");
	return typeof(return)(made);
}

// bounded: maxHeight, since each call halves `leaves`
// A balanced tree of `bytes` cut into leaves of near-equal size; empty, having built nothing that outlives it, on refusal.
private std.typecons.Nullable!(Node*) build(const(char)[] bytes, size_t leaves) {
	if (leaves == 0) return typeof(return)(null);
	if (leaves == 1) {
		Node* made = leaf(bytes);
		return made is null ? typeof(return).init : typeof(return)(made);
	}
	assert(bytes.length >= leaves, "every leaf gets at least one byte");

	immutable half = leaves / 2;
	size_t cut = cast(size_t) (cast(ulong) bytes.length * half / leaves);
	size_t rightLeaves = leaves - half;
	immutable splitsCrlf = cut > 0 && cut < bytes.length && bytes[cut - 1] == '\r' && bytes[cut] == '\n';
	if (splitsCrlf) {
		if (cut < half * maxLeaf && cut + 1 < bytes.length) {
			++cut;
		} else {
			// Both halves are full, so the `\r` moves right and the right half takes another leaf.
			assert(cut == half * maxLeaf, "only a full left half keeps the `\\r\\n` from moving left");
			assert(bytes.length == leaves * maxLeaf, "only a full text leaves the right half without room");
			--cut;
			++rightLeaves;
		}
	}

	assert(cut > 0, "the left half gets at least one byte");
	assert(cut < bytes.length, "the right half gets at least one byte");
	auto left = build(bytes[0 .. cut], half);
	if (left.isNull) return typeof(return).init;
	auto right = build(bytes[cut .. $], rightLeaves);
	if (right.isNull) {
		release(left.get);
		return typeof(return).init;
	}
	return fp.tree.join(NodeTree(), left.get, right.get);
}

// Replaces leaf-aligned range `low .. high` of `root` with `middleBytes`; empty, having released what it built, on refusal.
private std.typecons.Nullable!(Node*) splice(Node* root, size_t low, size_t high, const(char)[] middleBytes) {
	auto lowSplit = fp.tree.split(NodeTree(), root, low);
	if (lowSplit.isNull) return typeof(return).init;
	release(lowSplit.get.right);
	auto highSplit = fp.tree.split(NodeTree(), root, high);
	if (highSplit.isNull) {
		release(lowSplit.get.left);
		return typeof(return).init;
	}
	release(highSplit.get.left);
	auto middle = build(middleBytes, leafCount(middleBytes.length));
	if (middle.isNull) {
		release(lowSplit.get.left);
		release(highSplit.get.right);
		return typeof(return).init;
	}
	auto leftAndMiddle = fp.tree.join(NodeTree(), lowSplit.get.left, middle.get);
	if (leftAndMiddle.isNull) {
		release(highSplit.get.right);
		return typeof(return).init;
	}
	return fp.tree.join(NodeTree(), leftAndMiddle.get, highSplit.get.right);
}

// The leaf holding byte `at`, which must be below `root.size`.
private Leaf leafAround(Node* root, size_t at) {
	assert(root !is null, "there must be bytes to look in");
	assert(at < root.size, "the byte lies within the rope");

	immutable total = root.size;
	Node* node = root;
	size_t start = 0;
	size_t depth = 0;
	while (node.left !is null) {
		assert(nodeHeaderValid(node), "every node on the way down is well-formed");
		assert(depth < maxHeight, "a descent is no deeper than maxHeight");
		++depth;
		if (at < node.left.size) {
			node = node.left;
			continue;
		}
		start += node.left.size;
		at -= node.left.size;
		node = node.right;
	}

	assert(nodeHeaderValid(node), "the leaf reached is well-formed");
	assert(node.size > 0, "a leaf holds at least one byte");
	assert(start + node.size <= total, "the leaf lies within the rope");
	return Leaf(start, node.size);
}

// bounded: maxHeight
// Copies bytes `from .. until` of `node` to `out_`.
private void copyNodeRange(Node* node, size_t from, size_t until, char* out_) @trusted {
	if (node is null || from >= until) return;
	assert(nodeHeaderValid(node), "the node is well-formed");
	assert(until <= node.size, "the range lies within the node");
	assert(out_ !is null, "there is somewhere to copy to");

	if (node.left is null) {
		fp.lifecycle.copy(out_[0 .. until - from], bytesOf(node)[from .. until]);
		return;
	}
	immutable middle = node.left.size;
	if (from < middle) copyNodeRange(node.left, from, until < middle ? until : middle, out_);
	if (until <= middle) return;
	immutable rightFrom = from > middle ? from - middle : 0;
	immutable written = from < middle ? middle - from : 0;
	copyNodeRange(node.right, rightFrom, until - middle, out_ + written);
}

// bounded: maxHeight
private bool equalRange(Node* node, size_t start, const(char)[] expected) @trusted {
	if (expected.length == 0) return true;
	assert(node !is null, "there are bytes to compare against");
	assert(nodeHeaderValid(node), "the node is well-formed");
	assert(start + expected.length <= node.size, "the range lies within the node");

	if (node.left is null) return core.stdc.string.memcmp(bytesOf(node) + start, expected.ptr, expected.length) == 0;
	immutable middle = node.left.size;
	if (start + expected.length <= middle) return equalRange(node.left, start, expected);
	if (start >= middle) return equalRange(node.right, start - middle, expected);
	return equalRange(node.left, start, expected[0 .. middle - start]) && equalRange(node.right, 0, expected[middle - start .. $]);
}

// A version's nodes as a tree view for `fp.tree` walks, `join`, and `split`.
private struct NodeTree {
	alias Index = Node*;

	// wrapper: fp.tree.isAvlView protocol
	Node* left(Node* node) const @nogc nothrow { return node.left; }
	// wrapper: fp.tree.isAvlView protocol
	Node* right(Node* node) const @nogc nothrow { return node.right; }
	// wrapper: fp.tree.isAvlView protocol
	uint height(Node* node) const @nogc nothrow { return node.height; }
	// wrapper: fp.tree.hasWeight protocol
	size_t weight(Node* node) const @nogc nothrow { return node.size; }
	// wrapper: fp.tree reference-counting protocol
	void retain(Node* node) const @nogc nothrow { fp.rope.retain(node); }
	// wrapper: fp.tree reference-counting protocol
	void release(Node* node) const @nogc nothrow { fp.rope.release(node); }
	// wrapper: fp.tree.isAvlView protocol
	std.typecons.Nullable!(Node*) makeBinaryNode(Node* left, Node* right) const @nogc nothrow { return fp.rope.node(left, right); }
}

// O(1) structural check on one node without scanning leaf bytes.
private bool nodeHeaderValid(const Node* node) @trusted {
	if (node is null || node.refs == 0 || node.height > maxHeight) return false;
	if (node.size == 0 || node.newlines > node.size) return false;
	if (node.left is null) return node.right is null && node.height == 0 && node.size <= maxLeaf;
	if (node.right is null || node.left.refs == 0 || node.right.refs == 0) return false;

	immutable leftHeight = node.left.height;
	immutable rightHeight = node.right.height;
	immutable taller = leftHeight > rightHeight ? leftHeight : rightHeight;
	immutable shorter = leftHeight > rightHeight ? rightHeight : leftHeight;
	if (taller - shorter > 1 || node.height != taller + 1) return false;
	if (node.size != node.left.size + node.right.size) return false;
	if (node.size <= node.left.size || node.size <= node.right.size) return false;
	return node.newlines == node.left.newlines + node.right.newlines;
}

// O(1) check on a `Rope`'s root.
private bool rootValid(const Rope rope) {
	return rope.root is null || nodeHeaderValid(rope.root);
}

// Whether `node`'s own invariants hold, including its leaf line-break count.
private bool validNode(Node* node) @trusted {
	if (!nodeHeaderValid(node)) return false;
	if (node.left !is null) return true;

	const(char)[] bytes = bytesOf(node)[0 .. node.size];
	size_t newlines = 0;
	foreach (i; 0 .. node.size)
		newlines += fp.string.breaksLine(bytes, i);
	return node.newlines == newlines;
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	// More than any allocation sequence in these tests takes, so a loop raising the budget always ends.
	private enum size_t budgetLimit = 64;

	// Whether `rope` reads as `expected`, checked byte by byte, line by line, and through its balance.
	private bool same(const Rope rope, const(char)[] expected) @trusted {
		if (!equal(rope, expected) || !validateInvariants(rope)) return false;
		size_t line = 0;
		if (lineEnd(rope, 0) != fp.string.lineEnd(expected, 0)) return false;
		foreach (i; 0 .. expected.length) {
			if (!fp.string.breaksLine(expected, i)) continue;
			if (lineOf(rope, i) != line || lineStart(rope, line + 1) != i + 1) return false;
			if (lineOf(rope, i + 1) != line + 1) return false;
			if (lineEnd(rope, i + 1) != fp.string.lineEnd(expected, i + 1)) return false;
			++line;
		}
		if (lineOf(rope, expected.length) != line || lineBreakCount(rope) != line) return false;
		return lineStart(rope, line + 1) == fp.pointer.notFound;
	}

	private __gshared size_t liveBlocks;
	private __gshared fp.pointer.Allocator countedUnderlying;

	private void* countingAllocator(void* pointer, size_t size) {
		if (pointer is null && size) ++liveBlocks;
		if (pointer !is null && size == 0) --liveBlocks;
		return countedUnderlying(pointer, size);
	}
}

@system unittest {
	auto carriageReturn = leaf("a\r");
	auto lineFeed = leaf("\nb");
	auto splitCrlf = node(carriageReturn, lineFeed).get;
	scope(exit) release(splitCrlf);
	assert(!validateInvariants(Rope(splitCrlf)), "a \\r\\n split across leaves is caught");

	auto good = leaf("x\ny");
	scope(exit) release(good);
	assert(validateInvariants(Rope(good)), "a well-formed leaf holds the invariants");
	good.newlines = 0;
	assert(!validateInvariants(Rope(good)), "a wrong line count is caught");
	good.newlines = 1;
	good.size = 0;
	assert(!validateInvariants(Rope(good)), "an empty leaf is caught");
	good.size = 3;
	assert(validateInvariants(Rope(good)), "restoring the leaf restores the invariants");

	// Copying a rope onto itself keeps it: the destination already holds the version.
	auto kept = create("kept").get;
	scope(exit) free(kept);
	kept.copyTo(kept);
	assert(equal(kept, "kept"), "a self-copy keeps the text");
	assert(kept.root.refs == 1, "a self-copy leaves one owner");
}

@system unittest {
	countedUnderlying = fp.pointer.allocator;
	fp.pointer.allocator = &countingAllocator;
	scope(exit) fp.pointer.allocator = countedUnderlying;

	assert(same(Rope.init, ""), "the empty rope reads as nothing");
	static immutable mixed = "a\r\nb\rc\n\r\nd";
	auto breaks = create(mixed).get;
	assert(same(breaks, mixed), "every kind of line break is counted");
	assert(lineEnd(breaks, 1) == 1, "a line ends at the \\r of its \\r\\n");
	assert(lineEnd(breaks, 3) == 4, "a line ends at a lone \\r");
	free(breaks);
	fp.string.String model;
	foreach (i; 0 .. 3000)
		assert(fp.string.append(model, "x", i, " : T = ", i, "\n"), "appending a model line succeeds");
	scope(exit) fp.string.free(model);
	auto original = create(fp.string.slice(model)).get;
	assert(same(original, fp.string.slice(model)), "a large rope reads as its text");

	// A deterministic walk of edits: inserts, deletes and replacements, small and spanning many leaves.
	Rope current = share(original);
	static import fp.algorithms;
	auto random = fp.algorithms.createRandom(12_345);
	foreach (round; 0 .. 400) {
		immutable modelSize = fp.string.size(model);
		immutable start = fp.algorithms.randomBelow(random, modelSize + 1);
		immutable span = fp.algorithms.randomBelow(random, round % 7 == 0 ? 3 * maxLeaf : 8);
		immutable end = start + span > modelSize ? modelSize : start + span;
		const(char)[] insert = "q\n";
		if (round % 3 == 0) insert = "";
		if (round % 5 == 0) insert = "\nlong line inserted here, spanning bytes\n";
		auto edited = edit(current, start, end, insert).get;
		assert(fp.string.replaceRange(model, start, end - start, insert), "editing the model succeeds");
		assert(same(edited, fp.string.slice(model)), "each edit reads as the edited model");
		free(current);
		current = edited;
	}
	free(current);
	// The first version is untouched by every edit made from it and its successors.
	fp.string.free(model);
	foreach (i; 0 .. 3000)
		assert(fp.string.append(model, "x", i, " : T = ", i, "\n"), "appending a model line succeeds");
	assert(same(original, fp.string.slice(model)), "the first version is unchanged by later edits");

	// A one-byte edit to a large text copies at most a few leaves and a path of nodes.
	immutable before = liveBlocks;
	auto small = edit(original, 20_000, 20_001, "y").get;
	assert(liveBlocks - before <= 4 * (original.root.height + 2), "a one-byte edit allocates a path, not the text");
	free(small);
	assert(liveBlocks == before, "freeing the edit returns every block it took");

	// Inserting at the very start, and copying a range that spans leaves.
	auto prefixed = edit(original, 0, 0, "<<").get;
	assert(equalAt(prefixed, 0, "<<x0 : T = 0\n"), "an insert at the start leads the text");
	assert(size(prefixed) == size(original) + 2, "an insert at the start adds its bytes");
	free(prefixed);
	char[2 * maxLeaf] copied;
	copy(original, maxLeaf / 2, maxLeaf / 2 + copied.length, copied[]);
	assert(equalAt(original, maxLeaf / 2, copied[]), "a copy across leaves reads the right bytes");
	copy(original, 5, 5, copied[0 .. 0]);
	free(original);
	assert(liveBlocks == 1, "every rope block was freed, leaving only the model");
}

@system unittest {
	static immutable text = "a : T = 1\nb : T = 2\n";
	auto crRope = create("x : T\ry : T\r").get;
	scope(exit) free(crRope);
	assert(same(crRope, "x : T\ry : T\r"), "lone \\r breaks lines");
	auto crlfRope = create("x : T\r\ny : T\r\n").get;
	scope(exit) free(crlfRope);
	assert(same(crlfRope, "x : T\r\ny : T\r\n"), "\\r\\n breaks a line once");

	// A `\r\n` straddling an exact `maxLeaf` boundary in `create`, and an edit forming `\r\n` across leaves.
	fp.string.String boundary;
	scope(exit) fp.string.free(boundary);
	foreach (i; 0 .. maxLeaf - 1)
		assert(fp.string.concatenate(boundary, "a"), "building the text succeeds");
	assert(fp.string.concatenate(boundary, "\r\n"), "building the text succeeds");
	foreach (i; 0 .. maxLeaf - 1)
		assert(fp.string.concatenate(boundary, "b"), "building the text succeeds");
	auto crlfSplit = create(fp.string.slice(boundary)).get;
	scope(exit) free(crlfSplit);
	assert(same(crlfSplit, fp.string.slice(boundary)), "a \\r\\n at a leaf boundary stays in one leaf");
	auto crlfEdited = edit(crlfSplit, maxLeaf, maxLeaf + 1, "x").get;
	scope(exit) free(crlfEdited);
	auto crlfRestored = edit(crlfEdited, maxLeaf, maxLeaf + 1, "\n").get;
	scope(exit) free(crlfRestored);
	assert(same(crlfRestored, fp.string.slice(boundary)), "an edit forming \\r\\n keeps it in one leaf");

	// A `\r\n` straddling the cut of a text one byte short of two leaves; the cut moves right, into the left leaf's room.
	fp.string.String shortOfFull;
	scope(exit) fp.string.free(shortOfFull);
	foreach (i; 0 .. maxLeaf - 2)
		assert(fp.string.concatenate(shortOfFull, "a"), "building the text succeeds");
	assert(fp.string.concatenate(shortOfFull, "\r\n"), "building the text succeeds");
	foreach (i; 0 .. maxLeaf - 1)
		assert(fp.string.concatenate(shortOfFull, "b"), "building the text succeeds");
	assert(fp.string.size(shortOfFull) == 2 * maxLeaf - 1, "the text is one byte short of two full leaves");
	auto crlfMovedRight = create(fp.string.slice(shortOfFull)).get;
	scope(exit) free(crlfMovedRight);
	assert(validateInvariants(crlfMovedRight), "no leaf boundary splits the \\r\\n");
	assert(same(crlfMovedRight, fp.string.slice(shortOfFull)), "moving the cut keeps every byte in order");
	bool created = false;
	foreach (budget; 0 .. budgetLimit) {
		const allocator = fp.testing.limitAllocations(budget);
		std.typecons.Nullable!Rope made;
		made = create(text);
		fp.testing.restoreAllocator(allocator);
		if (made.isNull) continue;
		auto version_ = made.get;
		scope(exit) free(version_);
		assert(same(version_, text), "a create that got its allocations reads as its text");
		created = true;
		break;
	}
	assert(created, "some budget let create through");

	fp.string.String big;
	scope(exit) fp.string.free(big);
	foreach (i; 0 .. 10 * maxLeaf / 8)
		assert(fp.string.concatenate(big, "abcdefg\n"), "building the text succeeds");
	auto base = create(fp.string.slice(big)).get;
	scope(exit) free(base);
	bool editedOnce = false;
	foreach (budget; 0 .. budgetLimit) {
		const allocator = fp.testing.limitAllocations(budget);
		std.typecons.Nullable!Rope edited;
		edited = edit(base, 100, 3 * maxLeaf, "edit");
		fp.testing.restoreAllocator(allocator);
		assert(same(base, fp.string.slice(big)), "an edit, refused or not, leaves its base alone");
		if (edited.isNull) continue;
		auto version_ = edited.get;
		scope(exit) free(version_);
		assert(size(version_) == fp.string.size(big) - (3 * maxLeaf - 100) + 4, "the edit replaced the range");
		assert(equalAt(version_, 100, "edit"), "the replacement sits where the range was");
		editedOnce = true;
		break;
	}
	assert(editedOnce, "some budget let the edit through");

	// A replacement longer than two leaves is gathered on the heap rather than the stack, and that allocation is refused in turn too.
	const(char)[] wide = fp.string.slice(big)[0 .. 3 * maxLeaf];
	bool widened = false;
	foreach (budget; 0 .. budgetLimit) {
		const allocator = fp.testing.limitAllocations(budget);
		std.typecons.Nullable!Rope edited;
		edited = edit(base, 100, 200, wide);
		fp.testing.restoreAllocator(allocator);
		assert(same(base, fp.string.slice(big)), "an edit, refused or not, leaves its base alone");
		if (edited.isNull) continue;
		auto version_ = edited.get;
		scope(exit) free(version_);
		assert(size(version_) == fp.string.size(big) - 100 + wide.length, "the edit replaced the range");
		assert(equalAt(version_, 100, wide), "the long replacement sits where the range was");
		widened = true;
		break;
	}
	assert(widened, "some budget let the long edit through");

	// Random edits under random rations: a refused one leaves its version as it was, and the next starts from there.
	static import fp.algorithms;
	auto random = fp.algorithms.createRandom(99);
	Rope current = share(base);
	scope(exit) free(current);
	size_t refusals = 0;
	foreach (round; 0 .. 300) {
		immutable modelSize = fp.string.size(big);
		immutable start = fp.algorithms.randomBelow(random, modelSize + 1);
		immutable span = fp.algorithms.randomBelow(random, round % 5 == 0 ? 2 * maxLeaf : 16);
		immutable end = start + span > modelSize ? modelSize : start + span;
		const(char)[] insert = fp.algorithms.randomChance(random, 1, 3) ? "" : "inserted\r\nlines\n";
		const allocator = fp.testing.limitAllocations(fp.algorithms.randomBelow(random, 24));
		std.typecons.Nullable!Rope edited;
		edited = edit(current, start, end, insert);
		fp.testing.restoreAllocator(allocator);
		if (edited.isNull) {
			++refusals;
			assert(same(current, fp.string.slice(big)), "a refused edit leaves its version alone");
			continue;
		}
		assert(fp.string.replaceRange(big, start, end - start, insert), "editing the model succeeds");
		free(current);
		current = edited.get;
		assert(equal(current, fp.string.slice(big)), "each edit reads as the edited model");
		assert(validateInvariants(current), "each edit holds the invariants");
	}
	assert(refusals > 20, "the rations refused some edits");
	assert(refusals < 280, "the rations let most edits through");
}

@system unittest {
	static immutable string chunk = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
	auto big = create("x").get;
	scope(exit) free(big);
	foreach (i; 0 .. 3) {
		Rope longer;
		longer = edit(big, size(big), size(big), chunk).get;
		free(big);
		big = longer;
	}
	fp.dynarray.DynamicArray!Rope versions;
	assert(fp.dynarray.pushBack(versions, share(big)), "pushing a shared version succeeds");
	auto copies = fp.dynarray.clone(versions);
	assert(!copies.isNull, "cloning an array of ropes succeeds");
	assert(size(copies[0]) == 1 + 3 * chunk.length, "a cloned rope has the original's size");
	assert(equalAt(copies[0], 0, "x"), "a cloned rope starts like the original");
	assert(equalAt(copies[0], 1 + 2 * chunk.length, chunk), "a cloned rope ends like the original");
	fp.dynarray.free(versions);
	// Each dropped copy releases its share, and `big` still reads.
	fp.dynarray.free(copies);
	auto flat = text(big, 0, size(big)).get;
	scope(exit) fp.string.free(flat);
	assert(fp.string.size(flat) == size(big), "a flattened rope holds every byte");
	assert(equal(big, fp.string.slice(flat)), "a flattened rope reads as the rope");
	assert(flat.ptr[size(big)] == 0, "a flattened rope is NUL-terminated");
	auto middle = text(big, 100, 300).get;
	scope(exit) fp.string.free(middle);
	assert(fp.string.size(middle) == 200, "a range holds its bytes");
	assert(equalAt(big, 100, fp.string.slice(middle)), "a range reads as the rope there");
	assert(middle.ptr[200] == 0, "a range is NUL-terminated");
	assert(!text(Rope.init, 0, 0).isNull, "an empty range needs no allocation");
	assert(text(Rope.init, 0, 0).get.isNull, "an empty range is the empty string");
	const rationed = fp.testing.limitAllocations(0);
	assert(text(big, 0, size(big)).isNull, "a refused copy is null, as distinct from an empty rope");
	fp.testing.restoreAllocator(rationed);
}
