/// Text as a persistent rope, such as an editor's or a compiler's copy of a file being edited: versions are immutable and share every leaf an edit does not touch, so applying an edit, keeping the previous version to compare against, and finding a line or the line of an offset all cost O(log n), and line starts are kept by the tree rather than rescanned.
///
/// A `Rope` is one version.
/// Leaves hold at most `maxLeaf` bytes and are shared by reference count, so `share` gives another owner of a version in O(1), and each owner `free`s its own.
///
/// Examples:
/// ---
/// auto a = create("x : T\ny : T\n").get;
/// scope(exit) free(a);
/// auto b = edit(a, 6, 7, "z").get;
/// scope(exit) free(b);
/// assert(equalAt(a, 6, "y") && equalAt(b, 6, "z"));
/// assert(lineOf(b, 6) == 1 && lineStart(b, 1) == 6);
/// ---
module fp.rope;

static import core.stdc.string;
static import std.typecons;

static import fp.dynarray;
static import fp.pointer;
static import fp.string;
static import fp.tree;
version(unittest) static import fp.testing;

@nogc nothrow:


// --- types and layout --------------------------------------------------------

/// The most bytes a leaf holds.
/// An edit copies the leaves it touches, and a line lookup scans one leaf, so this bounds both.
enum size_t maxLeaf = 4096;

/// The most levels of nodes a version has above its leaves.
/// A version is balanced, so one holding every byte a 64-bit address space has is shallower than this, and every walk of the tree is at most this deep.
enum uint maxHeight = 96;

// A leaf has no children and its bytes follow the node; an internal node has both children.
// Nodes are immutable once built.
private struct Node {
	Node* left, right;
	size_t length;
	size_t newlines;
	uint refs;
	uint height;
}

// Stands for a tree an allocation refused to build: an operation given it releases its other inputs and returns it.
private __gshared Node refusedNode;
private __gshared Node* refused = &refusedNode;

/// One version of a text, released with `free`.
/// Copying it does not make another owner; `share` does.
/// A container holding ropes (`fp.lifecycle`) frees each it drops and shares each it copies.
struct Rope {
	private Node* root = null;

	// The `fp.lifecycle` hooks, which find `free` and `share` here by name.
	void finalize() @nogc nothrow { fp.rope.free(this); }
	void copyTo(ref Rope destination) @nogc nothrow { fp.rope.free(destination); destination = share(this); }
}

private char* bytesOf(Node* leaf) @trusted {
	assert(leaf !is null && leaf !is refused, "fp.rope: the bytes of no leaf");
	assert(leaf.left is null && leaf.right is null, "fp.rope: the bytes of an internal node");
	return cast(char*) (leaf + 1);
}


// --- nodes -------------------------------------------------------------------

private void retain(Node* n) {
	if (n is null || n is refused) return;
	assert(n.refs > 0, "fp.rope: retaining a freed node");
	assert(n.refs < uint.max, "fp.rope: a node's reference count would wrap");
	++n.refs;
}

// bounded: maxHeight
private void release(Node* n) @trusted {
	if (n is null || n is refused) return;
	assert(n.refs > 0, "fp.rope: releasing a freed node");
	assert(n.height <= maxHeight, "fp.rope: a node deeper than maxHeight");
	if (--n.refs) return;
	release(n.left);
	release(n.right);
	cast(void) fp.pointer.allocator(n, 0);
}

private Node* leaf(const(char)[] bytes) @trusted {
	assert(bytes.length <= maxLeaf);
	auto n = cast(Node*) fp.pointer.allocator(null, Node.sizeof + bytes.length);
	if (n is null) return refused;
	*n = Node(null, null, bytes.length, 0, 1, 0);
	core.stdc.string.memcpy(bytesOf(n), bytes.ptr, bytes.length);
	for (size_t i = 0; i < bytes.length; ++i)
		if (fp.string.breaksLine(bytes, i))
			++n.newlines;
	assert(n.newlines <= n.length, "fp.rope: a leaf with more line breaks than bytes");
	return n;
}

// Consumes `l` and `r`, which must be non-empty.
private Node* node(Node* l, Node* r) @trusted {
	if (l is refused || r is refused) {
		release(l);
		release(r);
		return refused;
	}
	auto n = cast(Node*) fp.pointer.allocator(null, Node.sizeof);
	if (n is null) {
		release(l);
		release(r);
		return refused;
	}
	assert(l !is null && r !is null && l.length > 0 && r.length > 0, "fp.rope: an internal node with an empty child");
	*n = Node(l, r, l.length + r.length, l.newlines + r.newlines, 1, (l.height > r.height ? l.height : r.height) + 1);
	assert(n.height <= maxHeight, "fp.rope: a version deeper than a balanced one can be");
	assert(n.length > l.length && n.length > r.length, "fp.rope: a node's length wrapped");
	return n;
}

// `node(l, r)` rotated back into balance; consumes both, whose heights differ by at most 2.
private Node* balance(Node* l, Node* r) {
	if (l is refused || r is refused) return node(l, r);
	assert(l !is null && r !is null, "fp.rope: balancing an empty side");
	assert((l.height > r.height ? l.height - r.height : r.height - l.height) <= 2, "fp.rope: balancing sides whose heights differ by more than 2");
	if (r.height > l.height + 1) {
		Node* a = r.left, b = r.right;
		retain(a);
		retain(b);
		release(r);
		if (b.height >= a.height) return node(node(l, a), b);
		retain(a.left);
		retain(a.right);
		Node* al = a.left, ar = a.right;
		release(a);
		return node(node(l, al), node(ar, b));
	}
	if (l.height > r.height + 1) {
		Node* a = l.left, b = l.right;
		retain(a);
		retain(b);
		release(l);
		if (a.height >= b.height) return node(a, node(b, r));
		retain(b.left);
		retain(b.right);
		Node* bl = b.left, br = b.right;
		release(b);
		return node(node(a, bl), node(br, r));
	}
	return node(l, r);
}

// bounded: maxHeight
// The concatenation of `a` and `b`, either of which may be empty; consumes both.
private Node* join(Node* a, Node* b) {
	if (a is refused || b is refused) {
		release(a);
		release(b);
		return refused;
	}
	if (a is null) return b;
	if (b is null) return a;
	assert(a.height <= maxHeight && b.height <= maxHeight, "fp.rope: joining a node deeper than maxHeight");
	assert(a.length > 0 && b.length > 0, "fp.rope: joining an empty node");
	if (a.height > b.height + 1) {
		Node* l = a.left, r = a.right;
		retain(l);
		retain(r);
		release(a);
		return balance(l, join(r, b));
	}
	if (b.height > a.height + 1) {
		Node* l = b.left, r = b.right;
		retain(l);
		retain(r);
		release(b);
		return balance(join(a, l), r);
	}
	return node(a, b);
}

// bounded: maxHeight
// `t`'s bytes before `at`, which must fall between leaves, into `l` and the rest into `r`; borrows `t`.
// Both are `refused` on refusal.
private void split(Node* t, size_t at, ref Node* l, ref Node* r) @trusted {
	if (t is null || at == 0) {
		retain(t);
		l = null;
		r = t;
		return;
	}
	if (at >= t.length) {
		retain(t);
		l = t;
		r = null;
		return;
	}
	assert(t.left !is null, "fp.rope.split: cut inside a leaf");
	assert(t.height <= maxHeight, "fp.rope.split: a node deeper than maxHeight");
	if (at <= t.left.length) {
		Node* lr;
		split(t.left, at, l, lr);
		retain(t.right);
		r = join(lr, t.right);
	} else {
		Node* rl;
		split(t.right, at - t.left.length, rl, r);
		retain(t.left);
		l = join(t.left, rl);
	}
	if (l is refused || r is refused) {
		release(l);
		release(r);
		l = r = refused;
	}
	assert(l is refused || ((l is null ? 0 : l.length) == at && (r is null ? 0 : r.length) == t.length - at), "fp.rope.split: the halves do not add up to the tree");
}

// bounded: maxHeight, since each call halves `leaves`
// A balanced tree of `bytes` cut into leaves of near-equal size.
private Node* build(const(char)[] bytes, size_t leaves) {
	if (leaves == 0) return null;
	if (leaves == 1) return leaf(bytes);
	assert(bytes.length >= leaves, "fp.rope: more leaves than bytes");
	immutable half = leaves / 2;
	size_t cut = bytes.length * half / leaves;
	if (cut > 0 && cut < bytes.length && bytes[cut - 1] == '\r' && bytes[cut] == '\n') ++cut;
	assert(cut > 0 && cut < bytes.length, "fp.rope: a cut that leaves a side empty");
	return node(build(bytes[0 .. cut], half), build(bytes[cut .. $], leaves - half));
}

// The start and length of the leaf holding byte `at`, which must be below `t.length`.
private void leafAround(Node* t, size_t at, out size_t start, out size_t length) {
	assert(t !is null && at < t.length, "fp.rope: a byte past the tree");
	immutable total = t.length;
	while (t.left !is null) {
		if (at < t.left.length) t = t.left;
		else {
			start += t.left.length;
			at -= t.left.length;
			t = t.right;
		}
	}
	length = t.length;
	assert(start + length <= total && length > 0, "fp.rope: a leaf past the tree");
}

// bounded: maxHeight
private void copyRange(Node* t, size_t start, size_t end, char* out_) @trusted {
	if (t is null || start >= end) return;
	assert(end <= t.length, "fp.rope: copying past the tree");
	assert(out_ !is null, "fp.rope: copying to nowhere");
	if (t.left is null) {
		core.stdc.string.memcpy(out_, bytesOf(t) + start, end - start);
		return;
	}
	immutable mid = t.left.length;
	if (start < mid) copyRange(t.left, start, end < mid ? end : mid, out_);
	if (end > mid) copyRange(t.right, start > mid ? start - mid : 0, end - mid, out_ + (start < mid ? mid - start : 0));
}

// bounded: maxHeight
private bool equalRange(Node* t, size_t start, const(char)[] s) @trusted {
	if (s.length == 0) return true;
	assert(t !is null && start + s.length <= t.length, "fp.rope: comparing past the tree");
	if (t.left is null) return core.stdc.string.memcmp(bytesOf(t) + start, s.ptr, s.length) == 0;
	immutable mid = t.left.length;
	if (start + s.length <= mid) return equalRange(t.left, start, s);
	if (start >= mid) return equalRange(t.right, start - mid, s);
	return equalRange(t.left, start, s[0 .. mid - start]) && equalRange(t.right, 0, s[mid - start .. $]);
}

// A version's nodes as a tree for `fp.tree`, which `validate` walks; every child it gives is non-null.
private struct NodeTree {
	alias Index = Node*;
	enum size_t maxDepth = maxHeight;

	NodeChildren children(Node* n) @nogc nothrow {
		return n.left is null ? NodeChildren(n.right, null) : NodeChildren(n.left, n.right);
	}
}

private struct NodeChildren {
	Node* first, second;
	bool empty() const @nogc nothrow { return first is null; }
	Node* front() @nogc nothrow { return first; }
	void popFront() @nogc nothrow {
		first = second;
		second = null;
	}
}

// Whether `n`'s own invariants hold, given that its children are non-null where it has them.
private bool validNode(Node* n) @trusted {
	if (n is refused || n.refs == 0 || n.height > maxHeight) return false;
	if (n.left is null) {
		size_t newlines = 0;
		foreach (i; 0 .. n.length) newlines += fp.string.breaksLine(bytesOf(n)[0 .. n.length], i);
		return n.right is null && n.height == 0 && n.length <= maxLeaf && n.newlines == newlines;
	}
	if (n.right is null) return false;
	immutable l = n.left.height, r = n.right.height;
	return (l > r ? l - r : r - l) <= 1 && n.height == (l > r ? l : r) + 1
		&& n.length == n.left.length + n.right.length && n.newlines == n.left.newlines + n.right.newlines;
}


// --- versions ----------------------------------------------------------------

/// Whether every invariant of `t`'s tree holds: it is balanced and no deeper than `maxHeight`, each node's length and line count are the sums of its children's, and each leaf holds at most `maxLeaf` bytes and counts its own line breaks.
/// It reads every byte; this module asserts it of each version it makes, which only debug and test builds check.
///
/// Examples:
/// ---
/// auto t = create("a\nb").get;
/// scope(exit) free(t);
/// assert(validate(t) && validate(Rope.init));
/// ---
bool validate(const Rope t) @trusted {
	if (t.root is null) return true;
	auto w = fp.tree.walk(NodeTree(), cast(Node*) t.root);
	foreach (step; w)
		if (step.event == fp.tree.Event.enter && !validNode(step.index)) return false;
	return w.status == fp.tree.Status.ok;
}

/// A new version holding a copy of `bytes`.
///
/// Returns null if allocation is refused, having allocated nothing that outlives the call.
///
/// Examples:
/// ---
/// auto t = create("abc").get;
/// scope(exit) free(t);
/// assert(length(t) == 3);
/// ---
std.typecons.Nullable!Rope create(const(char)[] bytes) {
	auto root = build(bytes, (bytes.length + maxLeaf - 1) / maxLeaf);
	if (root is refused) return typeof(return).init;
	assert(validate(Rope(root)), "fp.rope: made a version that breaks the tree's invariants");
	assert((root is null ? 0 : root.length) == bytes.length, "fp.rope.create: the version has the wrong length");
	return typeof(return)(Rope(root));
}

/// Another owner of `t`'s version, which the caller `free`s.
/// It cannot fail.
///
/// Examples:
/// ---
/// auto a = create("abc").get;
/// auto b = share(a);
/// free(a);
/// assert(equalAt(b, 0, "abc"));
/// free(b);
/// ---
Rope share(const Rope t) @trusted {
	assert(t.root !is refused, "fp.rope: sharing a refused version");
	immutable before = t.root is null ? 0 : t.root.refs;
	retain(cast(Node*) t.root);
	assert(t.root is null || t.root.refs == before + 1, "fp.rope: share did not take a reference");
	return Rope(cast(Node*) t.root);
}

/// Releases `t`'s version, leaving `t` empty.
/// Leaves another version shares stay alive with it.
///
/// Examples:
/// ---
/// auto t = create("abc").get;
/// free(t);
/// assert(length(t) == 0);
/// ---
void free(ref Rope t) {
	assert(t.root !is refused, "fp.rope: freeing a refused version");
	release(t.root);
	t.root = null;
}

/// A new version: `from` with bytes `start` to `end` replaced by `replacement`.
/// `from` is unchanged and shares every leaf the edit does not touch with the result.
/// `start <= end <= length(from)`.
///
/// Returns null if allocation is refused, leaving `from` as it was.
///
/// Examples:
/// ---
/// auto a = create("hello").get;
/// scope(exit) free(a);
/// auto b = edit(a, 1, 5, "i").get;
/// scope(exit) free(b);
/// assert(length(b) == 2 && equalAt(b, 0, "hi"));
/// ---
std.typecons.Nullable!Rope edit(const Rope from, size_t start, size_t end, const(char)[] replacement) @trusted {
	auto t = cast(Node*) from.root;
	immutable total = t is null ? 0 : t.length;
	assert(start <= end && end <= total, "fp.rope.edit: range out of bounds");
	// Widen to whole leaves so the split copies nothing, and take in a neighbour when the result would leave a small leaf.
	size_t low = start, high = end, at, size;
	if (start < total) {
		leafAround(t, start, at, size);
		low = at;
	}
	if (end > 0 && end < total) {
		leafAround(t, end - 1, at, size);
		high = at + size;
	} else if (end == 0 && total > 0) {
		leafAround(t, 0, at, size);
		high = size;
	}
	if ((high - low) - (end - start) + replacement.length < maxLeaf / 2) {
		if (low > 0) {
			leafAround(t, low - 1, at, size);
			low = at;
		}
		if (high < total) {
			leafAround(t, high, at, size);
			high = at + size;
		}
	}

	immutable middle = (start - low) + replacement.length + (high - end);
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
	copyRange(t, low, start, scratch);
	core.stdc.string.memcpy(scratch + (start - low), replacement.ptr, replacement.length);
	copyRange(t, end, high, scratch + (start - low) + replacement.length);

	Node* before, after, unused;
	split(t, low, before, unused);
	release(unused);
	split(t, high, unused, after);
	release(unused);
	auto root = join(join(before, build(scratch[0 .. middle], (middle + maxLeaf - 1) / maxLeaf)), after);
	if (root is refused) return typeof(return).init;
	assert(validate(Rope(root)), "fp.rope: made a version that breaks the tree's invariants");
	assert((root is null ? 0 : root.length) == total - (end - start) + replacement.length, "fp.rope.edit: the edited version has the wrong length");
	return typeof(return)(Rope(root));
}


// --- queries -----------------------------------------------------------------

/// The number of bytes in `t`.
///
/// Examples:
/// ---
/// assert(length(Rope.init) == 0);
/// ---
size_t length(const Rope t) {
	assert(t.root !is refused, "fp.rope: the length of a refused version");
	return t.root is null ? 0 : t.root.length;
}

/// The number of line breaks (`\n`, `\r\n` or lone `\r`) in `t`, one less than its number of lines.
///
/// Examples:
/// ---
/// auto t = create("a\nb\n").get;
/// scope(exit) free(t);
/// assert(lineBreakCount(t) == 2);
/// ---
size_t lineBreakCount(const Rope t) {
	assert(t.root !is refused, "fp.rope: the line breaks of a refused version");
	assert(t.root is null || t.root.newlines <= t.root.length, "fp.rope: more line breaks than bytes");
	return t.root is null ? 0 : t.root.newlines;
}

/// The 0-based line byte `at` lies on: the number of newlines before it.
/// `at` may be `length(t)`.
///
/// Examples:
/// ---
/// auto t = create("a\nbc\n").get;
/// scope(exit) free(t);
/// assert(lineOf(t, 0) == 0 && lineOf(t, 2) == 1 && lineOf(t, 5) == 2);
/// ---
size_t lineOf(const Rope t, size_t at) @trusted {
	assert(at <= length(t), "fp.rope.lineOf: offset out of bounds");
	auto n = cast(Node*) t.root;
	size_t line = 0;
	if (n is null) return 0;
	while (n.left !is null) {
		if (at < n.left.length) n = n.left;
		else {
			line += n.left.newlines;
			at -= n.left.length;
			n = n.right;
		}
	}
	assert(at <= n.length, "fp.rope.lineOf: an offset past its leaf");
	const(char)* bytes = bytesOf(n);
	for (size_t i = 0; i < at; ++i)
		if (fp.string.breaksLine(bytes[0 .. n.length], i))
			++line;
	assert(line <= lineBreakCount(t), "fp.rope.lineOf: a line past the last");
	return line;
}

/// The byte offset where 0-based line `line` starts.
///
/// Returns `fp.pointer.notFound` if `t` has fewer lines.
///
/// Examples:
/// ---
/// static import fp.pointer;
/// auto t = create("a\nbc\n").get;
/// scope(exit) free(t);
/// assert(lineStart(t, 0) == 0 && lineStart(t, 1) == 2 && lineStart(t, 2) == 5);
/// assert(lineStart(t, 3) == fp.pointer.notFound);
/// ---
size_t lineStart(const Rope t, size_t line) @trusted {
	if (line == 0) return 0;
	if (line > lineBreakCount(t)) return fp.pointer.notFound;
	auto n = cast(Node*) t.root;
	size_t base = 0;
	assert(n !is null, "fp.rope.lineStart: a line break in an empty version");
	while (n.left !is null) {
		if (line <= n.left.newlines) n = n.left;
		else {
			line -= n.left.newlines;
			base += n.left.length;
			n = n.right;
		}
	}
	assert(line > 0 && line <= n.newlines, "fp.rope.lineStart: a leaf without the line break counted for it");
	const(char)* bytes = bytesOf(n);
	for (size_t i = 0; i < n.length; ++i) {
		if (fp.string.breaksLine(bytes[0 .. n.length], i)) {
			if (--line == 0) return base + i + 1;
		}
	}
	assert(0, "fp.rope.lineStart: line count mismatch");
}

/// Where the line holding byte `start` of `t` ends, as `fp.string.lineEnd` finds it in a flat string: the offset of the line break after `start`, the `\r` of a `\r\n`, or `length(t)` if none follows.
/// `start` may be `length(t)`.
/// O(log n); it cannot fail.
///
/// Examples:
/// ---
/// auto t = create("ab\r\ncd\ne").get;
/// scope(exit) free(t);
/// assert(lineEnd(t, 0) == 2 && lineEnd(t, 2) == 2 && lineEnd(t, 4) == 6 && lineEnd(t, 7) == 8 && lineEnd(t, 8) == 8);
/// ---
size_t lineEnd(const Rope t, size_t start) {
	assert(start <= length(t), "fp.rope.lineEnd: offset out of bounds");
	immutable next = lineStart(t, lineOf(t, start) + 1);
	if (next == fp.pointer.notFound) return length(t);
	assert(next > start && next >= 1, "fp.rope.lineEnd: the next line starts before this one");
	return next >= 2 && equalAt(t, next - 2, "\r\n") ? next - 2 : next - 1;
}

/// Copies bytes `start` to `end` of `t` into `out_`, which must hold `end - start` bytes.
/// It cannot fail.
///
/// Examples:
/// ---
/// auto t = create("hello").get;
/// scope(exit) free(t);
/// char[3] buffer;
/// copy(t, 1, 4, buffer[]);
/// assert(buffer[] == "ell");
/// ---
void copy(const Rope t, size_t start, size_t end, char[] out_) @trusted {
	assert(start <= end && end <= length(t) && out_.length >= end - start, "fp.rope.copy: range out of bounds");
	assert(out_.ptr !is null || start == end, "fp.rope.copy: copying to nowhere");
	copyRange(cast(Node*) t.root, start, end, out_.ptr);
}

/// Whether `t`'s bytes from `start` are `s`; false if `t` ends first.
///
/// Examples:
/// ---
/// auto t = create("hello").get;
/// scope(exit) free(t);
/// assert(equalAt(t, 1, "ell") && !equalAt(t, 3, "lol"));
/// ---
bool equalAt(const Rope t, size_t start, const(char)[] s) @trusted {
	assert(s.ptr !is null || s.length == 0, "fp.rope.equalAt: a slice with a length but no bytes");
	if (start > length(t) || s.length > length(t) - start) return false;
	return equalRange(cast(Node*) t.root, start, s);
}

/// Whether `t` holds exactly the bytes of `s`.
///
/// Examples:
/// ---
/// auto t = create("hello").get;
/// scope(exit) free(t);
/// assert(equal(t, "hello") && !equal(t, "hell") && !equal(t, "hello!"));
/// assert(equal(Rope.init, ""));
/// ---
bool equal(const Rope t, const(char)[] s) {
	return length(t) == s.length && equalAt(t, 0, s);
}

/// Bytes `start` to `end` of `t` as a new fp string, null for an empty range; `start` and `end` must lie within `t`, `start` first.
/// Free the result with `fp.string.free`.
///
/// Returns an empty `Nullable`, rather than a null string, if the string could not be allocated.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto t = create("hello").get;
/// scope(exit) free(t);
/// char* middle = text(t, 1, 4).get;
/// scope(exit) fp.string.free(middle);
/// assert(fp.string.equal(middle, "ell"));
/// assert(text(t, 2, 2).get is null);
/// ---
std.typecons.Nullable!(char*) text(const Rope t, size_t start, size_t end) @trusted {
	assert(start <= end && end <= length(t), "fp.rope.text: range out of bounds");
	if (end == start) return typeof(return)(null);
	char* out_ = null;
	// The allocation's terminator, past the capacity, ends the string.
	if (fp.dynarray.growToSize(out_, end - start) is null) return typeof(return).init;
	copyRange(cast(Node*) t.root, start, end, out_);
	assert(fp.pointer.length(out_) == end - start && out_[end - start] == '\0', "fp.rope.text: a copy of the wrong length or unterminated");
	return typeof(return)(out_);
}

version(unittest) {
	static import core.stdc.stdio;

	// Whether `t` reads as `s`, checked byte by byte, line by line, and through its balance.
	private bool same(const Rope t, const(char)[] s) @trusted {
		if (!equal(t, s) || !validate(t)) return false;
		size_t line = 0;
		if (lineEnd(t, 0) != fp.string.lineEnd(s, 0)) return false;
		foreach (i; 0 .. s.length) {
			if (!fp.string.breaksLine(s, i)) continue;
			if (lineOf(t, i) != line || lineStart(t, line + 1) != i + 1 || lineOf(t, i + 1) != line + 1) return false;
			if (lineEnd(t, i + 1) != fp.string.lineEnd(s, i + 1)) return false;
			++line;
		}
		return lineOf(t, s.length) == line && lineBreakCount(t) == line && lineStart(t, line + 1) == fp.pointer.notFound;
	}

	private __gshared size_t liveBlocks;
	private __gshared fp.pointer.Allocator countedUnderlying;

	private void* countingAllocator(void* p, size_t size) {
		if (p is null && size) ++liveBlocks;
		if (p !is null && size == 0) --liveBlocks;
		return countedUnderlying(p, size);
	}
}

unittest { // versions: edits share what they leave alone, keep every older version intact, and stay balanced
	countedUnderlying = fp.pointer.allocator;
	fp.pointer.allocator = &countingAllocator;
	scope(exit) fp.pointer.allocator = countedUnderlying;

	assert(same(Rope.init, ""));
	static immutable mixed = "a\r\nb\rc\n\r\nd";
	auto breaks = create(mixed).get;
	assert(same(breaks, mixed) && lineEnd(breaks, 1) == 1 && lineEnd(breaks, 3) == 4);
	free(breaks);
	char* model = null;
	foreach (i; 0 .. 3000) {
		assert(fp.string.append(model, "x", i, " : T = ", i, "\n"));
	}
	scope(exit) fp.string.free(model);
	auto original = create(fp.string.slice(model)).get;
	assert(same(original, fp.string.slice(model)));

	// A deterministic walk of edits: inserts, deletes and replacements, small and spanning many leaves.
	Rope current = share(original);
	static import fp.algorithms;
	auto random = fp.algorithms.createRandom(12345);
	foreach (round; 0 .. 400) {
		immutable size = fp.string.length(model);
		immutable start = fp.algorithms.randomBelow(random, size + 1);
		immutable span = fp.algorithms.randomBelow(random, round % 7 == 0 ? 3 * maxLeaf : 8);
		immutable end = start + span > size ? size : start + span;
		const(char)[] insert = round % 5 == 0 ? "\nlong line inserted here, spanning bytes\n" : round % 3 == 0 ? "" : "q\n";
		auto edited = edit(current, start, end, insert).get;
		assert(fp.string.replaceRange(model, start, end - start, insert));
		assert(same(edited, fp.string.slice(model)));
		free(current);
		current = edited;
	}
	free(current);
	// The first version is untouched by every edit made from it and its successors.
	fp.string.free(model);
	model = null;
	foreach (i; 0 .. 3000) {
		assert(fp.string.append(model, "x", i, " : T = ", i, "\n"));
	}
	assert(same(original, fp.string.slice(model)));

	// A one-byte edit to a large text copies at most a few leaves and a path of nodes.
	immutable before = liveBlocks;
	auto small = edit(original, 20_000, 20_001, "y").get;
	assert(liveBlocks - before <= 4 * (original.root.height + 2));
	free(small);
	assert(liveBlocks == before);

	// Inserting at the very start, and copying a range that spans leaves.
	auto prefixed = edit(original, 0, 0, "<<").get;
	assert(equalAt(prefixed, 0, "<<x0 : T = 0\n") && length(prefixed) == length(original) + 2);
	free(prefixed);
	char[2 * maxLeaf] copied;
	copy(original, maxLeaf / 2, maxLeaf / 2 + copied.length, copied[]);
	assert(equalAt(original, maxLeaf / 2, copied[]));
	copy(original, 5, 5, copied[0 .. 0]);
	free(original);
	assert(liveBlocks == 1); // only the model
}

unittest { // refused allocations: create and edit return null and leave every version as it was
	static immutable text = "a : T = 1\nb : T = 2\n";
	auto crRope = create("x : T\ry : T\r").get;
	scope(exit) free(crRope);
	assert(same(crRope, "x : T\ry : T\r"));
	auto crlfRope = create("x : T\r\ny : T\r\n").get;
	scope(exit) free(crlfRope);
	assert(same(crlfRope, "x : T\r\ny : T\r\n"));
	for (size_t budget = 0;; ++budget) {
		auto allocator = fp.testing.limitAllocations(budget);
		auto made = create(text);
		fp.testing.restoreAllocator(allocator);
		if (made.isNull) continue;
		auto t = made.get;
		scope(exit) free(t);
		assert(same(t, text));
		break;
	}

	char* big = null;
	scope(exit) fp.string.free(big);
	foreach (i; 0 .. 10 * maxLeaf / 8) assert(fp.string.concatenate(big, "abcdefg\n"));
	auto base = create(fp.string.slice(big)).get;
	scope(exit) free(base);
	for (size_t budget = 0;; ++budget) {
		auto allocator = fp.testing.limitAllocations(budget);
		auto edited = edit(base, 100, 3 * maxLeaf, "edit");
		fp.testing.restoreAllocator(allocator);
		assert(same(base, fp.string.slice(big)));
		if (edited.isNull) continue;
		auto t = edited.get;
		scope(exit) free(t);
		assert(length(t) == fp.string.length(big) - (3 * maxLeaf - 100) + 4 && equalAt(t, 100, "edit"));
		break;
	}

	// A walk of edits, each under a random ration: a refused one leaves the version it edited as it was, and the next starts from there.
	static import fp.algorithms;
	auto random = fp.algorithms.createRandom(99);
	Rope current = share(base);
	scope(exit) free(current);
	size_t refusals = 0;
	foreach (round; 0 .. 300) {
		immutable size = fp.string.length(big);
		immutable start = fp.algorithms.randomBelow(random, size + 1);
		immutable span = fp.algorithms.randomBelow(random, round % 5 == 0 ? 2 * maxLeaf : 16);
		immutable end = start + span > size ? size : start + span;
		const(char)[] insert = fp.algorithms.randomChance(random, 1, 3) ? "" : "inserted\r\nlines\n";
		auto allocator = fp.testing.limitAllocations(fp.algorithms.randomBelow(random, 24));
		auto edited = edit(current, start, end, insert);
		fp.testing.restoreAllocator(allocator);
		if (edited.isNull) {
			++refusals;
			assert(same(current, fp.string.slice(big)));
			continue;
		}
		assert(fp.string.replaceRange(big, start, end - start, insert));
		free(current);
		current = edited.get;
		assert(equal(current, fp.string.slice(big)) && validate(current));
	}
	assert(refusals > 20 && refusals < 280);
}

unittest { // a container of ropes shares each it copies and frees each it drops; text flattens a rope across leaves
	static import fp.dynarray;
	static import fp.string;
	auto big = create("x").get;
	scope(exit) free(big);
	foreach (i; 0 .. 3) {
		auto longer = edit(big, length(big), length(big), "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef").get;
		free(big);
		big = longer;
	}
	Rope* versions = null;
	assert(fp.dynarray.pushBack(versions, share(big)));
	Rope* copies = fp.dynarray.clone(versions);
	assert(copies !is null && equal(copies[0], "x" ~ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
		~ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
		~ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"));
	fp.dynarray.free(versions);
	fp.dynarray.free(copies); // each dropped copy releases its share; `big` still reads
	char* flat = text(big, 0, length(big)).get;
	scope(exit) fp.string.free(flat);
	assert(fp.string.length(flat) == length(big) && equal(big, fp.string.slice(flat)) && flat[length(big)] == 0);
	char* middle = text(big, 100, 300).get;
	scope(exit) fp.string.free(middle);
	assert(fp.string.length(middle) == 200 && equalAt(big, 100, fp.string.slice(middle)) && middle[200] == 0);
	assert(!text(Rope.init, 0, 0).isNull && text(Rope.init, 0, 0).get is null);
	auto rationed = fp.testing.limitAllocations(0);
	assert(text(big, 0, length(big)).isNull); // refused, as distinct from an empty rope
	fp.testing.restoreAllocator(rationed);
}
