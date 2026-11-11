/// Algorithms over any tree, whatever stores it: a flat preorder array, a pointer tree, or entities listing their children.
/// The caller describes the storage with a view, and the algorithms walk, compare, check, copy and remove through it, never converting to a container of their own.
///
/// A view is a small struct over storage it does not own, with these protocol members:
/// - `Index`, the type naming one node, compared with `==`.
/// - `maxDepth`, the deepest a node may lie below the root a walk starts at; deeper input is reported, never a stack overflow.
/// - `children(Index)`, a node's children in order: a slice, or a range with `empty`, `front` and `popFront`.
/// - Optionally `noParent` and `parent(Index)`, its container or `noParent`, which `ancestors`, `depthOf`, `isAncestor` and `validate` use.
/// - Optionally `appendChild(Index parent, payload)`, returning the new child or an empty `Nullable` when refused, and `removeNode(Index)`, removing a leaf, which `copySubtree` and `removeSubtree` use.
///
/// Nothing here allocates: a walk keeps its stack in itself, `maxDepth + 1` frames.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], [3], []];
/// auto tree = Adjacency(lists);
/// uint[4] order;
/// size_t n = 0;
/// foreach (i; nodes!(Order.postorder)(tree, 0)) order[n++] = i;
/// assert(order == [1, 3, 2, 0] && count(tree, 0).get == 4 && height(tree, 0).get == 2);
/// ---
module fp.tree;

static import std.typecons;
version(unittest) {
	static import fp.algorithms;
	static import fp.dynarray;
	static import fp.testing;
}


// --- views -------------------------------------------------------------------

/// Whether `View` is a tree view: it has `Index`, `maxDepth` and `children`.
///
/// Examples:
/// ---
/// static assert(isView!Adjacency && !isView!int);
/// ---
enum isView(View) = is(View.Index) && is(typeof(View.maxDepth) : size_t) && is(typeof((View v, View.Index i) => v.children(i)));

/// Whether view `View` also names each node's parent, through `parent` and `noParent`.
///
/// Examples:
/// ---
/// static assert(!hasParent!Adjacency);
/// ---
enum hasParent(View) = isView!View && is(typeof(View.noParent) : View.Index) && is(typeof((View v, View.Index i) { View.Index p = v.parent(i); }));

/// Whether view `View` can remove a leaf, through `removeNode`, and names parents, as `removeSubtree` needs.
///
/// Examples:
/// ---
/// static assert(!canRemove!Adjacency);
/// ---
enum canRemove(View) = hasParent!View && is(typeof((View v, View.Index i) { v.removeNode(i); }));

/// A view over a tree given as each node's list of children, nodes numbered from 0.
/// It names no parents, and walks at most 64 deep.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], []];
/// assert(Adjacency(lists).children(0) == [1]);
/// ---
struct Adjacency {
	const(uint[])[] lists; /// Node `i`'s children are `lists[i]`.

	alias Index = uint; /// A node's number.
	enum size_t maxDepth = 64; /// The deepest a walk goes.

	/// Node `i`'s children.
	///
	/// Examples:
	/// ---
	/// static immutable uint[][] lists = [[]];
	/// assert(Adjacency(lists).children(0).length == 0);
	/// ---
	const(uint)[] children(uint i) const @nogc nothrow {
		assert(i < lists.length, "fp.tree.Adjacency: a node past the lists");
		return lists[i];
	}
}


@nogc nothrow:


// --- walking -----------------------------------------------------------------

/// Where a walk is at a node.
enum Event : ubyte {
	enter, /// Before its children.
	between, /// Between two of its children.
	leave, /// After its children.
}

/// One step of a walk.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[]];
/// immutable step = walk(Adjacency(lists), 0).front;
/// assert(step.index == 0 && step.depth == 0 && step.event == Event.enter && step.child == 0);
/// ---
struct Step(Index) {
	Index index; /// The node.
	size_t depth; /// How far below the walk's root it is, the root being 0.
	Event event; /// Where the walk is at it.
	size_t child; /// How many of its children have been walked: 0 on `enter`, at least 1 on `between`, all of them on `leave`.
}

/// How a walk went.
enum Status : ubyte {
	ok, /// Every node so far was within the view's `maxDepth`.
	tooDeep, /// A node lay deeper than the view's `maxDepth`, so the walk stopped there.
}

// A slice as a range, so a frame steps through either the same way.
private struct Each(E) {
	E[] items;
	bool empty() const { return items.length == 0; }
	E front() { return items[0]; }
	void popFront() { items = items[1 .. $]; }
}

private template ChildrenOf(View) {
	alias Given = typeof(View.init.children(View.Index.init));
	static if (is(Given == E[], E)) alias ChildrenOf = Each!E;
	else alias ChildrenOf = Given;
}

private ChildrenOf!View childrenOf(View, I)(ref View view, I i) if (is(I : View.Index)) {
	static if (is(ChildrenOf!View == Each!E, E)) return ChildrenOf!View(view.children(i));
	else return view.children(i);
}

private struct Frame(View) {
	View.Index index;
	ChildrenOf!View rest;
	size_t visited;
}

/// A walk over a tree from `walk`, a range of `Step`s: each node's `enter`, a `between` after each child but its last, and its `leave`.
/// It holds its own stack, so it is not copyable; iterate it with `foreach`, which does not copy it, and read `status` after.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], []];
/// auto w = walk(Adjacency(lists), 0);
/// size_t betweens = 0;
/// foreach (step; w) if (step.event == Event.between) ++betweens;
/// assert(betweens == 1 && w.status == Status.ok);
/// ---
struct Walk(View) {
	static assert(isView!View, "fp.tree.Walk: not a tree view");

	View view; /// The view walked through.
	Status status; /// Whether every node was within `View.maxDepth`.
	private Step!(View.Index) current;
	// Never read before written, so a walk does not pay to clear `maxDepth + 1` frames.
	private Frame!View[View.maxDepth + 1] frames = void;
	private size_t open;

	@disable this(this);

	/// Whether the walk is over.
	///
	/// Examples:
	/// ---
	/// static immutable uint[][] lists = [[]];
	/// auto w = walk(Adjacency(lists), 0);
	/// w.popFront();
	/// assert(!w.empty);
	/// w.popFront();
	/// assert(w.empty);
	/// ---
	bool empty() const { return open == 0; }

	/// Ditto
	Step!(View.Index) front() {
		assert(open > 0, "fp.tree: the front of a finished walk");
		return current;
	}

	/// Ditto
	void popFront() {
		assert(open > 0, "fp.tree: stepping a finished walk");
		final switch (current.event) {
			case Event.enter:
				if (frames[open - 1].rest.empty) current.event = Event.leave;
				else descend(this);
				break;
			case Event.between:
				descend(this);
				break;
			case Event.leave:
				--open;
				if (open == 0) return;
				auto parent = &frames[open - 1];
				++parent.visited;
				current = Step!(View.Index)(parent.index, open - 1, parent.rest.empty ? Event.leave : Event.between, parent.visited);
		}
		assert(open <= frames.length && (open == 0 || current.depth == open - 1), "fp.tree: a step at a depth its stack does not hold");
	}

	/// Calls `body_` with each step, as `foreach` does.
	///
	/// Examples:
	/// ---
	/// static immutable uint[][] lists = [[1], []];
	/// size_t steps = 0;
	/// foreach (step; walk(Adjacency(lists), 0)) ++steps;
	/// assert(steps == 4);
	/// ---
	int opApply(scope int delegate(Step!(View.Index)) @nogc nothrow body_) {
		for (; !empty; popFront())
			if (immutable stop = body_(current)) return stop;
		return 0;
	}
}

private void descend(View)(ref Walk!View w) {
	auto top = &w.frames[w.open - 1];
	assert(!top.rest.empty, "fp.tree: descending into no child");
	View.Index child = top.rest.front;
	top.rest.popFront();
	if (w.open == w.frames.length) {
		w.status = Status.tooDeep;
		w.open = 0;
		return;
	}
	w.frames[w.open] = Frame!View(child, childrenOf(w.view, child), 0);
	++w.open;
	w.current = Step!(View.Index)(child, w.open - 1, Event.enter, 0);
}

private void start(View, I)(ref Walk!View w, View view, I root) if (is(I : View.Index)) {
	w.view = view;
	w.status = Status.ok;
	w.frames[0] = Frame!View(root, childrenOf(w.view, root), 0);
	w.open = 1;
	w.current = Step!(View.Index)(root, 0, Event.enter, 0);
}

/// A walk of the tree under `root` through `view`, starting at `root`'s `enter`.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], []];
/// auto w = walk(Adjacency(lists), 0);
/// assert(w.front.index == 0 && w.front.event == Event.enter);
/// ---
Walk!View walk(View, I)(View view, I root) if (is(I : View.Index)) {
	Walk!View w;
	start(w, view, root);
	return w;
}

/// Makes `w` go straight to the `leave` of the node it has just entered, skipping its children; that `leave` has `child` 0.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], []];
/// auto w = walk(Adjacency(lists), 0);
/// skipChildren(w);
/// assert(w.front.event == Event.leave && w.front.index == 0);
/// w.popFront();
/// assert(w.empty);
/// ---
void skipChildren(View)(ref Walk!View w) {
	assert(!w.empty && w.current.event == Event.enter, "fp.tree.skipChildren: not just entered a node");
	w.current.event = Event.leave;
}


/// The node `w` has open at `depth`, which is at most the current step's: that step's node at its own depth, and its ancestor at each depth above.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], [2], []];
/// auto w = walk(Adjacency(lists), 0);
/// w.popFront();
/// w.popFront();
/// assert(w.front.index == 2 && openAt(w, 2) == 2 && openAt(w, 1) == 1 && openAt(w, 0) == 0);
/// ---
View.Index openAt(View)(ref Walk!View w, size_t depth) {
	assert(!w.empty && depth <= w.current.depth, "fp.tree.openAt: a depth the walk has nothing open at");
	assert(w.frames[w.current.depth].index == w.current.index, "fp.tree.openAt: a step whose node is not its frame's");
	return w.frames[depth].index;
}


// --- orders ------------------------------------------------------------------

/// Which order `Nodes` gives nodes in.
enum Order : ubyte {
	preorder, /// Each node before its children.
	inorder, /// Each node after its first child and before the rest: the textbook order of a binary tree.
	postorder, /// Each node after its children.
}

private bool keeps(Order order, Index)(Step!Index step) {
	static if (order == Order.preorder) return step.event == Event.enter;
	else static if (order == Order.postorder) return step.event == Event.leave;
	else return (step.event == Event.between && step.child == 1) || (step.event == Event.leave && step.child <= 1);
}

/// The nodes of a tree in one order, from `nodes`: a range of indices.
/// Like the `Walk` it holds, it is not copyable; read `walk.status` after iterating it.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], []];
/// auto given = nodes!(Order.inorder)(Adjacency(lists), 0);
/// assert(given.front == 1);
/// given.popFront();
/// assert(given.front == 0);
/// ---
struct Nodes(View, Order order) {
	Walk!View walk; /// The walk it filters.

	/// Whether every node has been given.
	///
	/// Examples:
	/// ---
	/// static immutable uint[][] lists = [[]];
	/// auto given = nodes!(Order.preorder)(Adjacency(lists), 0);
	/// given.popFront();
	/// assert(given.empty);
	/// ---
	bool empty() const { return walk.empty; }

	/// Ditto
	View.Index front() { return walk.front.index; }

	/// Ditto
	void popFront() {
		walk.popFront();
		settle(this);
	}

	/// Calls `body_` with each node, as `foreach` does.
	///
	/// Examples:
	/// ---
	/// static immutable uint[][] lists = [[1], []];
	/// uint last = 9;
	/// foreach (i; nodes!(Order.preorder)(Adjacency(lists), 0)) last = i;
	/// assert(last == 1);
	/// ---
	int opApply(scope int delegate(View.Index) @nogc nothrow body_) {
		for (; !empty; popFront())
			if (immutable stop = body_(front)) return stop;
		return 0;
	}
}

private void settle(View, Order order)(ref Nodes!(View, order) given) {
	while (!given.walk.empty && !keeps!order(given.walk.current)) given.walk.popFront();
}

/// The nodes under `root`, `root` included, in `order`: for a node with one child, `Order.inorder` gives it after the child.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], [3], []];
/// uint[4] pre, in_, post;
/// size_t n = 0, m = 0, k = 0;
/// foreach (i; nodes!(Order.preorder)(Adjacency(lists), 0)) pre[n++] = i;
/// foreach (i; nodes!(Order.inorder)(Adjacency(lists), 0)) in_[m++] = i;
/// foreach (i; nodes!(Order.postorder)(Adjacency(lists), 0)) post[k++] = i;
/// assert(pre == [0, 1, 2, 3] && in_ == [1, 0, 3, 2] && post == [1, 3, 2, 0]);
/// ---
Nodes!(View, order) nodes(Order order, View, I)(View view, I root) if (is(I : View.Index)) {
	Nodes!(View, order) result;
	start(result.walk, view, root);
	settle(result);
	return result;
}

// --- queries -----------------------------------------------------------------

/// The number of nodes under `root`, `root` included; empty if one lies deeper than `View.maxDepth`.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], []];
/// assert(count(Adjacency(lists), 0).get == 3 && count(Adjacency(lists), 1).get == 1);
/// ---
std.typecons.Nullable!size_t count(View, I)(View view, I root) if (is(I : View.Index)) {
	auto w = walk(view, root);
	size_t n = 0;
	foreach (step; w) if (step.event == Event.enter) ++n;
	return w.status == Status.ok ? typeof(return)(n) : typeof(return).init;
}

/// How far below `root` its deepest node lies, 0 for a leaf; empty if that is deeper than `View.maxDepth`.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], [2], []];
/// assert(height(Adjacency(lists), 0).get == 2 && height(Adjacency(lists), 2).get == 0);
/// ---
std.typecons.Nullable!size_t height(View, I)(View view, I root) if (is(I : View.Index)) {
	auto w = walk(view, root);
	size_t deepest = 0;
	foreach (step; w) if (step.depth > deepest) deepest = step.depth;
	return w.status == Status.ok ? typeof(return)(deepest) : typeof(return).init;
}

/// The first node under `root`, in preorder and `root` included, for which `predicate(index)` holds; empty if none within `View.maxDepth` does.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], []];
/// assert(find!(i => i > 1)(Adjacency(lists), 0).get == 2 && find!(i => i > 5)(Adjacency(lists), 0).isNull);
/// ---
std.typecons.Nullable!(View.Index) find(alias predicate, View, I)(View view, I root) if (is(I : View.Index)) {
	foreach (i; nodes!(Order.preorder)(view, root))
		if (predicate(i)) return typeof(return)(i);
	return typeof(return).init;
}

/// The ancestors of a node, nearest first, from `ancestors`.
/// It asserts the chain ends within `View.maxDepth + 1` steps, as a tree's does.
///
/// Examples:
/// ---
/// static immutable uint[] parents = [Parents.noParent, 0];
/// assert(ancestors(Parents(parents), 1).front == 0);
/// ---
struct Ancestors(View) {
	static assert(hasParent!View, "fp.tree.Ancestors: a view that names no parents");

	View view; /// The view stepped through.
	View.Index front; /// The ancestor at the front, or `View.noParent` once none are left.
	private size_t remaining;

	/// Whether every ancestor has been given.
	///
	/// Examples:
	/// ---
	/// static immutable uint[] parents = [Parents.noParent, 0];
	/// auto up = ancestors(Parents(parents), 1);
	/// assert(!up.empty && up.front == 0);
	/// up.popFront();
	/// assert(up.empty);
	/// ---
	bool empty() const { return front == View.noParent; }

	/// Ditto
	void popFront() {
		assert(front != View.noParent, "fp.tree: stepping past the root");
		assert(remaining > 0, "fp.tree: a parent chain longer than maxDepth, so a cycle or a tree too deep");
		--remaining;
		front = view.parent(front);
	}
}

/// The ancestors of `index`, nearest first, `index` excluded.
///
/// Examples:
/// ---
/// static immutable uint[] parents = [Parents.noParent, 0, 1];
/// uint[2] up;
/// size_t n = 0;
/// foreach (a; ancestors(Parents(parents), 2)) up[n++] = a;
/// assert(up == [1, 0]);
/// ---
Ancestors!View ancestors(View, I)(View view, I index) if (is(I : View.Index)) {
	return Ancestors!View(view, view.parent(index), View.maxDepth + 1);
}

/// How many ancestors `index` has: 0 for a root.
///
/// Examples:
/// ---
/// static immutable uint[] parents = [Parents.noParent, 0, 1];
/// assert(depthOf(Parents(parents), 2) == 2 && depthOf(Parents(parents), 0) == 0);
/// ---
size_t depthOf(View, I)(View view, I index) if (is(I : View.Index)) {
	size_t depth = 0;
	foreach (_; ancestors(view, index)) ++depth;
	return depth;
}

/// Whether `ancestor` is an ancestor of `index`; a node is not its own.
///
/// Examples:
/// ---
/// static immutable uint[] parents = [Parents.noParent, 0, 1];
/// assert(isAncestor(Parents(parents), 0, 2) && !isAncestor(Parents(parents), 2, 0) && !isAncestor(Parents(parents), 1, 1));
/// ---
bool isAncestor(View, I, J)(View view, I ancestor, J index) if (is(I : View.Index) && is(J : View.Index)) {
	foreach (a; ancestors(view, index))
		if (a == ancestor) return true;
	return false;
}

/// A view naming only each node's parent, nodes numbered from 0; it lists no children, so walks see each node as a leaf.
/// It is for `ancestors`, `depthOf` and `isAncestor` over a parent table.
///
/// Examples:
/// ---
/// static immutable uint[] parents = [Parents.noParent, 0];
/// assert(Parents(parents).parent(1) == 0);
/// ---
struct Parents {
	const(uint)[] parents; /// Node `i`'s parent is `parents[i]`.

	alias Index = uint; /// A node's number.
	enum size_t maxDepth = 64; /// The longest parent chain.
	enum uint noParent = uint.max; /// A root's parent.

	/// No children.
	///
	/// Examples:
	/// ---
	/// static immutable uint[] parents = [Parents.noParent];
	/// assert(Parents(parents).children(0).length == 0);
	/// ---
	const(uint)[] children(uint i) const @nogc nothrow {
		assert(i < parents.length, "fp.tree.Parents: a node past the table");
		return null;
	}

	/// Node `i`'s parent, or `noParent`.
	///
	/// Examples:
	/// ---
	/// static immutable uint[] parents = [Parents.noParent];
	/// assert(Parents(parents).parent(0) == Parents.noParent);
	/// ---
	uint parent(uint i) const @nogc nothrow {
		assert(i < parents.length, "fp.tree.Parents: a node past the table");
		return parents[i];
	}
}


// --- comparing and checking --------------------------------------------------

/// Whether the trees under `rootA` through `a` and `rootB` through `b` have the same shape, with `nodesEqual(indexA, indexB)` holding for each pair of nodes in the same place.
/// The views may store their trees differently.
/// Empty if a node lies deeper than its view's `maxDepth` before the trees are found to differ.
///
/// Examples:
/// ---
/// static immutable uint[][] x = [[1], []], y = [[], [0]];
/// assert(equal!((i, j) => true)(Adjacency(x), 0, Adjacency(y), 1).get);
/// assert(!equal!((i, j) => i == j)(Adjacency(x), 0, Adjacency(y), 1).get);
/// ---
std.typecons.Nullable!bool equal(alias nodesEqual, A, I, B, J)(A a, I rootA, B b, J rootB) if (is(I : A.Index) && is(J : B.Index)) {
	auto x = walk(a, rootA);
	auto y = walk(b, rootB);
	for (; !x.empty && !y.empty; x.popFront(), y.popFront()) {
		immutable s = x.front, t = y.front;
		if (s.event != t.event || s.depth != t.depth) return typeof(return)(false);
		if (s.event == Event.enter && !nodesEqual(s.index, t.index)) return typeof(return)(false);
	}
	if (x.status != Status.ok || y.status != Status.ok) return typeof(return).init;
	return typeof(return)(x.empty && y.empty);
}

/// Whether the tree under `root` is one: no node lies deeper than `View.maxDepth`, which a cycle would, and, where the view names parents, each node's parent is the node listing it.
/// Shared children are caught only through parents, so a view without them is checked for depth alone.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], []], cycle = [[0]];
/// assert(validate(Adjacency(lists), 0) && !validate(Adjacency(cycle), 0));
/// ---
bool validate(View, I)(View view, I root) if (is(I : View.Index)) {
	auto w = walk(view, root);
	foreach (step; w) {
		static if (hasParent!View)
			if (step.event == Event.enter && step.depth > 0 && view.parent(step.index) != openAt(w, step.depth - 1)) return false;
	}
	return w.status == Status.ok;
}


// --- copying and removing ----------------------------------------------------

/// Removes `root` and every node under it, leaves first, through `view.removeNode`.
/// Asserts the tree is within `View.maxDepth`, since a view that can remove nodes is one a program built.
///
/// Examples:
/// ---
/// // See the module's tests for a view that can remove nodes.
/// static assert(!__traits(compiles, removeSubtree(Adjacency.init, 0)));
/// ---
void removeSubtree(View, I)(View view, I root) if (is(I : View.Index)) {
	static assert(canRemove!View, "fp.tree.removeSubtree: a view that cannot remove a leaf or name a parent");
	View.Index at = root;
	size_t depth = 0;
	for (;;) {
		auto children = childrenOf(view, at);
		if (!children.empty) {
			++depth;
			assert(depth <= View.maxDepth, "fp.tree.removeSubtree: a tree deeper than maxDepth");
			at = children.front;
			continue;
		}
		if (depth == 0) {
			assert(at == root, "fp.tree.removeSubtree: climbed out of the subtree");
			view.removeNode(at);
			return;
		}
		immutable up = view.parent(at);
		view.removeNode(at);
		at = up;
		--depth;
	}
}

/// Copies the tree under `root` through `from` to a new child of `parent` through `to`, each node's payload `convert(fromIndex)`, in order.
/// Returns the copy's root, or an empty `Nullable` if `to.appendChild` refused or a node lies deeper than `From.maxDepth`, leaving `to` as it was.
///
/// Examples:
/// ---
/// // See the module's tests for a view that can append and remove nodes.
/// static assert(!__traits(compiles, copySubtree!(i => i)(Adjacency.init, 0, Adjacency.init, 0)));
/// ---
std.typecons.Nullable!(To.Index) copySubtree(alias convert, From, I, To, J)(From from, I root, To to, J parent) if (is(I : From.Index) && is(J : To.Index)) {
	static assert(canRemove!To, "fp.tree.copySubtree: a destination that cannot remove what a refused copy began");
	To.Index[From.maxDepth + 1] made;
	auto w = walk(from, root);
	foreach (step; w) {
		if (step.event != Event.enter) continue;
		auto child = to.appendChild(step.depth == 0 ? parent : made[step.depth - 1], convert(step.index));
		if (child.isNull) {
			if (step.depth > 0) removeSubtree(to, made[0]);
			return typeof(return).init;
		}
		made[step.depth] = child.get;
	}
	if (w.status != Status.ok) {
		removeSubtree(to, made[0]);
		return typeof(return).init;
	}
	return typeof(return)(made[0]);
}


version(unittest) {
	// A tree as nodes holding their children, the model the tests check every other view against.
	private struct Model {
		uint* parents = null;
		uint** lists = null;
		int* payloads = null;
	}

	private void free(ref Model m) {
		foreach (i; 0 .. fp.dynarray.length(m.lists)) fp.dynarray.free(m.lists[i]);
		fp.dynarray.free(m.lists);
		fp.dynarray.free(m.parents);
		fp.dynarray.free(m.payloads);
		m = Model.init;
	}

	private struct ModelView {
	@nogc nothrow:
		Model* model;
		alias Index = uint;
		enum size_t maxDepth = 5;
		enum uint noParent = uint.max;

		const(uint)[] children(uint i) { return fp.dynarray.slice(model.lists[i]); }
		uint parent(uint i) { return model.parents[i]; }

		std.typecons.Nullable!uint appendChild(uint parent, int payload) {
			immutable i = cast(uint) fp.dynarray.length(model.lists);
			uint* none = null;
			if (!fp.dynarray.pushBack(model.lists, none)) return typeof(return).init;
			if (!fp.dynarray.pushBack(model.parents, parent) || !fp.dynarray.pushBack(model.payloads, payload) || (parent != noParent && !fp.dynarray.pushBack(model.lists[parent], i))) {
				cast(void) fp.dynarray.resize(model.lists, i);
				cast(void) fp.dynarray.resize(model.parents, i);
				cast(void) fp.dynarray.resize(model.payloads, i);
				return typeof(return).init;
			}
			return typeof(return)(i);
		}

		// Leaves the node's slot, so no other index moves.
		void removeNode(uint i) {
			assert(fp.dynarray.length(model.lists[i]) == 0, "fp.tree: removing a node with children");
			immutable p = model.parents[i];
			if (p != noParent) {
				auto at = fp.dynarray.slice(model.lists[p]);
				foreach (k, c; at) if (c == i) { cast(void) fp.dynarray.removeAt(model.lists[p], k); break; }
			}
			model.parents[i] = noParent;
		}
	}

	// A tree as nodes in preorder, each knowing where its subtree ends.
	private struct FlatNode {
		uint skip;
		uint parent;
		int payload;
	}

	private struct FlatChildren {
	@nogc nothrow:
		const(FlatNode)* nodes;
		uint next, end;
		bool empty() const { return next >= end; }
		uint front() const { return next; }
		void popFront() { next = nodes[next].skip; }
	}

	private struct FlatView {
	@nogc nothrow:
		FlatNode** nodes;
		alias Index = uint;
		enum size_t maxDepth = 5;
		enum uint noParent = uint.max;

		FlatChildren children(uint i) { return FlatChildren(*nodes, i + 1, (*nodes)[i].skip); }
		uint parent(uint i) { return (*nodes)[i].parent; }

		std.typecons.Nullable!uint appendChild(uint parent, int payload) {
			immutable at = parent == noParent ? cast(uint) fp.dynarray.length(*nodes) : (*nodes)[parent].skip;
			if (!fp.dynarray.insert(*nodes, at, FlatNode(at + 1, parent, payload))) return typeof(return).init;
			// Nodes after the new one move up by one; of those before it, only its ancestors grow.
			foreach (k, ref n; fp.dynarray.slice(*nodes)) {
				if (k > at) {
					++n.skip;
					if (n.parent != noParent && n.parent >= at) ++n.parent;
				} else if (k < at && parent != noParent && k <= parent && n.skip >= at) ++n.skip;
			}
			return typeof(return)(at);
		}

		void removeNode(uint i) {
			assert((*nodes)[i].skip == i + 1, "fp.tree: removing a node with children");
			cast(void) fp.dynarray.removeAt(*nodes, i);
			foreach (ref n; fp.dynarray.slice(*nodes)) {
				if (n.skip > i) --n.skip;
				if (n.parent != noParent && n.parent > i) --n.parent;
			}
		}
	}

	// bounded: ModelView.maxDepth, which the tests keep every tree they walk this way within
	private void reference(Order order)(ref Model m, uint i, ref uint* out_) {
		auto list = fp.dynarray.slice(m.lists[i]);
		static if (order == Order.preorder) assert(fp.dynarray.pushBack(out_, i));
		foreach (k, c; list) {
			reference!order(m, c, out_);
			static if (order == Order.inorder) if (k == 0) assert(fp.dynarray.pushBack(out_, i));
		}
		static if (order == Order.inorder) if (list.length == 0) assert(fp.dynarray.pushBack(out_, i));
		static if (order == Order.postorder) assert(fp.dynarray.pushBack(out_, i));
	}

	private void checkOrder(Order order)(ref Model m, uint root) {
		uint* expected = null, got = null;
		scope(exit) {
			fp.dynarray.free(expected);
			fp.dynarray.free(got);
		}
		reference!order(m, root, expected);
		auto given = nodes!order(ModelView(&m), root);
		foreach (i; given) assert(fp.dynarray.pushBack(got, i));
		assert(given.walk.status == Status.ok && fp.dynarray.slice(got) == fp.dynarray.slice(expected));
	}

	// Grows a random tree under one root, no deeper than `deepest`.
	private uint grow(ref Model m, ref fp.algorithms.Random random, size_t size, size_t deepest) {
		auto view = ModelView(&m);
		immutable root = view.appendChild(ModelView.noParent, 0).get;
		foreach (_; 1 .. size) {
			immutable parent = cast(uint) fp.algorithms.randomBelow(random, fp.dynarray.length(m.lists));
			if (depthOf(view, parent) >= deepest) continue;
			assert(!view.appendChild(parent, cast(int) fp.algorithms.randomBelow(random, 4)).isNull);
		}
		return root;
	}
}

unittest {
	static immutable uint[][] lists = [[1, 2, 3], [4], [], [], []];
	auto tree = Adjacency(lists);
	static immutable Event[] events = [Event.enter, Event.enter, Event.enter, Event.leave, Event.leave, Event.between, Event.enter, Event.leave, Event.between, Event.enter, Event.leave, Event.leave];
	static immutable size_t[] children = [0, 0, 0, 0, 1, 1, 0, 0, 2, 0, 0, 3];
	size_t n = 0;
	foreach (step; walk(tree, 0)) {
		assert(step.event == events[n] && step.child == children[n]);
		++n;
	}
	assert(n == events.length);

	auto w = walk(tree, 0);
	w.popFront();
	assert(w.front.index == 1);
	skipChildren(w);
	assert(w.front.event == Event.leave && w.front.child == 0);
	w.popFront();
	assert(w.front.event == Event.between && w.front.index == 0 && w.front.child == 1);

	size_t before = 0;
	foreach (step; walk(tree, 0)) {
		if (step.index == 2) break;
		++before;
	}
	assert(before == 6 && count(tree, 0).get == 5);
}

unittest {
	foreach (seed; 0 .. 200) {
		auto random = fp.algorithms.createRandom(seed);
		Model m;
		scope(exit) free(m);
		immutable root = grow(m, random, 1 + fp.algorithms.randomBelow(random, 30), ModelView.maxDepth);
		auto model = ModelView(&m);
		assert(validate(model, root));
		checkOrder!(Order.preorder)(m, root);
		checkOrder!(Order.inorder)(m, root);
		checkOrder!(Order.postorder)(m, root);

		FlatNode* flat = null;
		scope(exit) fp.dynarray.free(flat);
		auto flatView = FlatView(&flat);
		auto previous = fp.testing.limitAllocations(fp.algorithms.randomBelow(random, 40));
		auto copied = copySubtree!(i => m.payloads[i])(model, root, flatView, FlatView.noParent);
		fp.testing.restoreAllocator(previous);
		if (copied.isNull) {
			assert(fp.dynarray.length(flat) == 0);
			copied = copySubtree!(i => m.payloads[i])(model, root, flatView, FlatView.noParent);
		}
		assert(!copied.isNull && copied.get == 0 && validate(flatView, 0));
		assert(count(flatView, 0).get == count(model, root).get && height(flatView, 0).get == height(model, root).get);
		assert(equal!((i, j) => m.payloads[i] == flat[j].payload)(model, root, flatView, 0).get);
		assert(find!(j => flat[j].payload == 3)(flatView, 0).isNull == find!(i => m.payloads[i] == 3)(model, root).isNull);

		immutable last = cast(uint) fp.dynarray.length(flat) - 1;
		assert(depthOf(flatView, last) <= ModelView.maxDepth && (last == 0 || isAncestor(flatView, 0, last)));
		if (last > 0) {
			immutable parent = flat[last].parent;
			flat[last].parent = last;
			assert(!validate(flatView, 0));
			flat[last].parent = parent;
		}
		flat[last].payload = 9;
		assert(!equal!((i, j) => m.payloads[i] == flat[j].payload)(model, root, flatView, 0).get);
		assert(equal!((i, j) => true)(model, root, flatView, 0).get);

		// Growing, then removing, the k-th node in preorder in both keeps them the same shape.
		immutable k = cast(uint) fp.algorithms.randomBelow(random, last + 1);
		uint inModel = root, steps = 0;
		foreach (i; nodes!(Order.preorder)(model, root)) if (steps++ == k) { inModel = i; break; }
		if (depthOf(model, inModel) < ModelView.maxDepth) {
			assert(!model.appendChild(inModel, 0).isNull && !flatView.appendChild(k, 0).isNull);
			assert(validate(flatView, 0) && equal!((i, j) => true)(model, root, flatView, 0).get);
		}
		if (k == 0) continue;
		removeSubtree(model, inModel);
		removeSubtree(flatView, k);
		assert(validate(flatView, 0) && validate(model, root));
		assert(equal!((i, j) => true)(model, root, flatView, 0).get);
	}
}

unittest {
	Model m;
	scope(exit) free(m);
	auto model = ModelView(&m);
	uint at = model.appendChild(ModelView.noParent, 0).get;
	immutable root = at;
	foreach (_; 0 .. ModelView.maxDepth + 1) at = model.appendChild(at, 0).get;
	assert(count(model, root).isNull && height(model, root).isNull && !validate(model, root));
	assert(equal!((i, j) => true)(model, root, model, root).isNull);
	assert(!equal!((i, j) => true)(model, root, model, at).get);
	FlatNode* flat = null;
	scope(exit) fp.dynarray.free(flat);
	assert(copySubtree!(i => 0)(model, root, FlatView(&flat), FlatView.noParent).isNull && fp.dynarray.length(flat) == 0);
	assert(depthOf(model, at) == ModelView.maxDepth + 1 && isAncestor(model, root, at) && !isAncestor(model, at, root));

	foreach (granted; 0 .. 3) {
		immutable before = fp.dynarray.length(m.lists);
		auto previous = fp.testing.limitAllocations(granted);
		immutable child = model.appendChild(root, 0);
		fp.testing.restoreAllocator(previous);
		assert(child.isNull == (fp.dynarray.length(m.lists) == before));
	}

	static immutable uint[] parents = [Parents.noParent, 0, 0];
	auto table = Parents(parents);
	assert(count(table, 0).get == 1 && depthOf(table, 2) == 1 && !isAncestor(table, 1, 2) && isAncestor(table, 0, 1));
}
