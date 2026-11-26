/// Zero-allocation tree algorithms (traversals, comparisons, validation, subtree copy/remove, and AVL balancing) that work over any tree representation via a lightweight view struct.
///
/// Define a view struct over your storage with:
/// - `Index`: node identifier type supporting `==`.
/// - `maxDepth`: maximum supported traversal depth (fixed stack frames avoid heap allocation and stack overflow).
/// - `children(Index)`: returns a node's children as a slice or input range (or define `left`/`right` for binary trees).
/// - Optionally `noParent` and `parent(Index)` for upward queries (`ancestors`, `depthOf`, `isAncestor`, `validateInvariants`).
/// - Optionally `appendChild` and `removeNode` for `copySubtree` and `removeSubtree`.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], [3], []];
/// auto tree = Adjacency(lists);
/// uint[4] order;
/// size_t filled = 0;
/// foreach (i; nodes!(Order.postorder)(tree, 0)) order[filled++] = i;
/// assert(order == [1, 3, 2, 0]);
/// assert(count(tree, 0).get == 4);
/// assert(height(tree, 0).get == 2);
/// ---
module fp.tree;

static import std.typecons;
version(unittest) {
	static import fp.algorithms;
	static import fp.dynarray;
	static import fp.testing;
}


@nogc nothrow:


// --- public types and views --------------------------------------------------

/// The most levels an AVL tree in memory can have: `F(h + 3) - 1 <= 2^(size_t.sizeof * 8)`.
///
/// Examples:
/// ---
/// static assert(maxAvlDepth >= 48);
/// ---
enum size_t maxAvlDepth = size_t.sizeof == 4 ? 48 : 96;

/// How deep `Adjacency` and `Parents` walk.
///
/// Examples:
/// ---
/// static assert(Adjacency.maxDepth == listedMaxDepth);
/// static assert(Parents.maxDepth == listedMaxDepth);
/// ---
enum size_t listedMaxDepth = 64;

/// Whether `View` is a tree view: it has `Index`, `maxDepth`, and `children` (or binary `left` and `right`).
///
/// Params:
///   View = Type to test.
///
/// Examples:
/// ---
/// static assert(isView!Adjacency);
/// static assert(!isView!int);
/// ---
enum isView(View) = is(View.Index)
	&& is(typeof(View.maxDepth) : size_t)
	&& (is(typeof((View view, View.Index index) => view.children(index))) || hasBinaryLinks!View);

/// Whether view `View` also names each node's parent, through `parent` and `noParent`.
///
/// Params:
///   View = Type to test.
///
/// Examples:
/// ---
/// static assert(!hasParent!Adjacency);
/// ---
enum hasParent(View) = isView!View
	&& is(typeof(View.noParent) : View.Index)
	&& namesParents!View;

/// Whether view `View` can remove a leaf, through `removeNode`, and names parents, as `removeSubtree` needs.
///
/// Params:
///   View = Type to test.
///
/// Examples:
/// ---
/// static assert(!canRemove!Adjacency);
/// ---
enum canRemove(View) = hasParent!View && is(typeof((View view, View.Index index) { view.removeNode(index); }));

/// Whether `View` is a binary AVL tree view: `Index`, `children` (or `left` and `right`), and `makeBinaryNode(left, right)` returning `Index` or `Nullable!Index`.
/// Optionally it may define `maxDepth` (defaulting to `maxAvlDepth`), `emptyNode` (defaulting to `Index.init`), `height` (O(1); otherwise computed in O(n)), `retain`/`release`, and `weight` (for `split`).
///
/// Params:
///   View = Type to test.
///
/// Examples:
/// ---
/// static assert(!isAvlView!Adjacency);
/// ---
enum isAvlView(View) = is(View.Index)
	&& (is(typeof((ref View view, View.Index index) => view.children(index))) || hasBinaryLinks!View)
	&& makesBinaryNodes!View;

/// Whether binary AVL view `View` also tracks subtree weights through `weight`, as `split` needs.
///
/// Params:
///   View = Type to test.
///
/// Examples:
/// ---
/// static assert(!hasWeight!Adjacency);
/// ---
enum hasWeight(View) = isAvlView!View && weighs!View;

/// A view over a tree given as each node's list of children, nodes numbered from 0.
/// It names no parents, and walks at most `listedMaxDepth` deep.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], []];
/// assert(Adjacency(lists).children(0) == [1]);
/// ---
struct Adjacency {
	alias Index = uint; /// A node's number.
	const(Index[])[] lists; /// Each node's children, indexed by node.

	enum size_t maxDepth = listedMaxDepth; /// The deepest a walk goes.

	/// The children of `node`.
	///
	/// Params:
	///   node = Node index in `lists`.
	///
	/// Returns: Slice of the child indices of `node`.
	///
	/// Examples:
	/// ---
	/// static immutable uint[][] lists = [[]];
	/// assert(Adjacency(lists).children(0).length == 0);
	/// ---
	const(Index)[] children(Index node) const @nogc nothrow {
		assert(node < lists.length, "a node past the lists");

		return lists[node];
	}
}

/// A view naming only each node's parent, nodes numbered from 0; it lists no children, so walks see each node as a leaf.
/// It is for `ancestors`, `depthOf` and `isAncestor` over a parent table, and follows a chain at most `listedMaxDepth` long.
///
/// Examples:
/// ---
/// static immutable uint[] parents = [Parents.noParent, 0];
/// assert(Parents(parents).parent(1) == 0);
/// ---
struct Parents {
	alias Index = uint; /// A node's number.
	const(Index)[] parents; /// Each node's parent, indexed by node.

	enum size_t maxDepth = listedMaxDepth; /// The longest parent chain.
	enum Index noParent = Index.max; /// A root's parent.

	/// No children.
	///
	/// Params:
	///   node = Node index.
	///
	/// Returns: Empty slice (parents-only view has no children).
	///
	/// Examples:
	/// ---
	/// static immutable uint[] parents = [Parents.noParent];
	/// assert(Parents(parents).children(0).length == 0);
	/// ---
	const(Index)[] children(Index node) const @nogc nothrow {
		assert(node < parents.length, "a node past the table");

		return null;
	}

	/// The parent of `node`, or `noParent`.
	///
	/// Params:
	///   node = Node index in `parents`.
	///
	/// Returns: Parent index of `node`, or `noParent`.
	///
	/// Examples:
	/// ---
	/// static immutable uint[] parents = [Parents.noParent];
	/// assert(Parents(parents).parent(0) == Parents.noParent);
	/// ---
	Index parent(Index node) const @nogc nothrow {
		assert(node < parents.length, "a node past the table");

		return parents[node];
	}
}

/// Where a walk is at a node.
enum Event : ubyte {
	enter, /// Before its children.
	between, /// Between two of its children.
	leave, /// After its children.
}

/// The two halves `split` cuts a balanced binary tree into.
///
/// Params:
///   Index = Node index type.
///
/// Examples:
/// ---
/// auto halves = Split!uint(1, 2);
/// assert(halves.left == 1);
/// assert(halves.right == 2);
/// ---
struct Split(Index) {
	Index left; /// Everything before the cut.
	Index right; /// Everything from the cut onward.
}

/// One step of a walk.
///
/// Params:
///   Index = Node index type.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[]];
/// immutable step = walk(Adjacency(lists), 0).front;
/// assert(step.index == 0);
/// assert(step.depth == 0);
/// assert(step.event == Event.enter);
/// assert(step.child == 0);
/// ---
struct Step(Index) {
	size_t depth; /// How far below the walk's root it is, the root being 0.
	size_t child; /// How many of its children have been walked: 0 on `enter`, at least 1 on `between`, all of them on `leave`.
	Index index; /// The node.
	Event event; /// Where the walk is at it.
}

/// How a walk went.
enum Status : ubyte {
	ok, /// Every node so far was within the view's `maxDepth`.
	tooDeep, /// A node lay deeper than the view's `maxDepth`, so the walk stopped there.
}

/// A walk over a tree from `walk`, a range of `Step`s: each node's `enter`, a `between` after each child but its last, and its `leave`.
/// It holds its own stack, so it is not copyable; iterate it with `foreach`, which does not copy it, and read `status` after.
///
/// Params:
///   View = Tree view type.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], []];
/// auto walker = walk(Adjacency(lists), 0);
/// size_t betweens = 0;
/// foreach (step; walker) if (step.event == Event.between) ++betweens;
/// assert(betweens == 1);
/// assert(walker.status == Status.ok);
/// ---
struct Walk(View) {
	static assert(isView!View || isAvlView!View, "not a tree view");

	View view; /// The view walked through.
	Status status; /// Whether every node was within `maxDepth`.
	Step!(View.Index) current; /// The current walk step.
	// Never read before written, so a walk does not pay to clear `maxDepth + 1` frames.
	Frame!View[maxDepthOf!View + 1] frames = void; /// Active ancestor stack frames.
	size_t open; /// Number of open frames on the stack.

	@disable this(this);

	/// Whether the walk is over.
	///
	/// Returns: True when the walk has finished.
	///
	/// Examples:
	/// ---
	/// static immutable uint[][] lists = [[]];
	/// auto walker = walk(Adjacency(lists), 0);
	/// walker.popFront();
	/// assert(!walker.empty);
	/// walker.popFront();
	/// assert(walker.empty);
	/// ---
	bool empty() const { return open == 0; }

	/// Ditto
	Step!(View.Index) front() {
		assert(open > 0, "the front of a finished walk");

		return current;
	}

	/// Ditto
	void popFront() {
		assert(open > 0, "stepping a finished walk");

		final switch (current.event) {
			case Event.enter:
				if (frames[open - 1].rest.empty) {
					current.event = Event.leave;
				} else {
					descend(this);
				}
				break;
			case Event.between:
				descend(this);
				break;
			case Event.leave:
				--open;
				if (open == 0) return;
				auto parent = &frames[open - 1];
				++parent.visited;
				immutable event = parent.rest.empty ? Event.leave : Event.between;
				current = Step!(View.Index)(open - 1, parent.visited, parent.index, event);
		}

		assert(open <= frames.length, "the stack never holds more than its frames");
		assert(open == 0 || current.depth == open - 1, "a step sits at the depth its stack holds");
	}

	/// Calls `body` with each step, as `foreach` does.
	///
	/// Params:
	///   body = Loop body delegate invoked for each walk `Step`.
	///
	/// Returns: Zero if completed, or the nonzero `break` code returned by `body`.
	///
	/// Examples:
	/// ---
	/// static immutable uint[][] lists = [[1], []];
	/// size_t steps = 0;
	/// foreach (step; walk(Adjacency(lists), 0)) ++steps;
	/// assert(steps == 4);
	/// ---
	int opApply(scope int delegate(Step!(View.Index)) @nogc nothrow body) {
		while (!empty) {
			immutable stop = body(current);
			if (stop != 0) return stop;
			popFront();
		}
		return 0;
	}
}

/// Which order `Nodes` gives nodes in.
enum Order : ubyte {
	preorder, /// Each node before its children.
	inorder, /// Each node after its first child and before the rest: the textbook order of a binary tree.
	postorder, /// Each node after its children.
}

/// The nodes of a tree in one order, from `nodes`: a range of indices.
/// Like the `Walk` it holds, it is not copyable; read `walk.status` after iterating it.
///
/// Params:
///   View = Tree view type.
///   order = Traversal order (`preorder`, `inorder`, or `postorder`).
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
	/// Returns: True when no more nodes remain.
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

	/// Calls `body` with each node, as `foreach` does.
	///
	/// Params:
	///   body = Loop body delegate invoked for each visited node index.
	///
	/// Returns: Zero if completed, or the nonzero `break` code returned by `body`.
	///
	/// Examples:
	/// ---
	/// static immutable uint[][] lists = [[1], []];
	/// uint last = 9;
	/// foreach (i; nodes!(Order.preorder)(Adjacency(lists), 0)) last = i;
	/// assert(last == 1);
	/// ---
	int opApply(scope int delegate(View.Index) @nogc nothrow body) {
		while (!empty) {
			immutable stop = body(front);
			if (stop != 0) return stop;
			popFront();
		}
		return 0;
	}
}

/// A non-negative count or depth, wrapped in a struct so `Nullable!Size` is an aggregate.
struct Size {
	size_t value; /// The count or depth.
	alias value this;
}

/// The ancestors of a node, nearest first, from `ancestors`.
/// It asserts the chain ends within `View.maxDepth + 1` steps, as a tree's does.
///
/// Params:
///   View = Tree view type supporting `parent`.
///
/// Examples:
/// ---
/// static immutable uint[] parents = [Parents.noParent, 0];
/// assert(ancestors(Parents(parents), 1).front == 0);
/// ---
struct Ancestors(View) {
	static assert(hasParent!View, "a view that names no parents");

	View view; /// The view stepped through.
	View.Index front; /// The ancestor at the front, or `View.noParent` once none are left.
	size_t remaining; /// Maximum remaining ancestor steps before hitting `maxDepth`.

	/// Whether every ancestor has been given.
	///
	/// Returns: True when no more ancestors remain.
	///
	/// Examples:
	/// ---
	/// static immutable uint[] parents = [Parents.noParent, 0];
	/// auto up = ancestors(Parents(parents), 1);
	/// assert(!up.empty);
	/// assert(up.front == 0);
	/// up.popFront();
	/// assert(up.empty);
	/// ---
	bool empty() const { return front == View.noParent; }

	/// Ditto
	void popFront() {
		assert(front != View.noParent, "stepping past the root");
		assert(remaining > 0, "a parent chain longer than maxDepth, so a cycle or a tree too deep");

		--remaining;
		front = view.parent(front);
	}
}

/// A boolean comparison result, wrapped in a struct so `Nullable!Match` is an aggregate.
struct Match {
	bool value; /// Whether the two trees matched.
	alias value this;
}


// --- walking and orders ------------------------------------------------------

/// A walk of the tree under `root` through `view`, starting at `root`'s `enter`.
///
/// Params:
///   view = Tree view providing child traversal.
///   root = Root node index where the walk begins.
///
/// Returns: Non-copyable `Walk!View` positioned at `root`'s `enter` step.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], []];
/// auto walker = walk(Adjacency(lists), 0);
/// assert(walker.front.index == 0);
/// assert(walker.front.event == Event.enter);
/// ---
Walk!View walk(View, I)(View view, I root) if (is(I : View.Index)) {
	Walk!View walker;
	start(walker, view, root);
	return walker;
}

/// Makes `walker` go straight to the `leave` of the node it has just entered, skipping its children; that `leave` has `child` 0.
///
/// Params:
///   View = Tree view type.
///   walker = Active walk currently at a node's `enter` step.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], []];
/// auto walker = walk(Adjacency(lists), 0);
/// walker.skipChildren();
/// assert(walker.front.event == Event.leave);
/// assert(walker.front.index == 0);
/// walker.popFront();
/// assert(walker.empty);
/// ---
void skipChildren(View)(ref Walk!View walker) {
	assert(!walker.empty, "a finished walk has no node to skip");
	assert(walker.current.event == Event.enter, "only a node just entered can have its children skipped");

	walker.current.event = Event.leave;
}

/// The node `walker` has open at `depth`, which is at most the current step's: that step's node at its own depth, and its ancestor at each depth above.
///
/// Params:
///   View = Tree view type.
///   walker = Active walk to inspect.
///   depth = Depth whose open node is wanted, at most the current step's.
///
/// Returns: Node index currently open at `depth` on `walker`'s stack.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], [2], []];
/// auto walker = walk(Adjacency(lists), 0);
/// walker.popFront();
/// walker.popFront();
/// assert(walker.front.index == 2);
/// assert(walker.openAt(2) == 2);
/// assert(walker.openAt(1) == 1);
/// assert(walker.openAt(0) == 0);
/// ---
View.Index openAt(View)(ref Walk!View walker, size_t depth) {
	assert(!walker.empty, "a finished walk has nothing open");
	assert(depth <= walker.current.depth, "a depth the walk has nothing open at");
	assert(walker.frames[walker.current.depth].index == walker.current.index, "a step whose node is not its frame's");

	return walker.frames[depth].index;
}

/// The nodes under `root`, `root` included, in `order`: for a node with one child, `Order.inorder` gives it after the child.
///
/// Params:
///   order = Traversal order (`preorder`, `inorder`, or `postorder`).
///   view = Tree view providing child traversal.
///   root = Root node index of the subtree to traverse.
///
/// Returns: Non-copyable `Nodes!(View, order)` range.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], [3], []];
/// uint[4] pre, in_, post;
/// size_t preCount = 0, inCount = 0, postCount = 0;
/// foreach (i; nodes!(Order.preorder)(Adjacency(lists), 0)) pre[preCount++] = i;
/// foreach (i; nodes!(Order.inorder)(Adjacency(lists), 0)) in_[inCount++] = i;
/// foreach (i; nodes!(Order.postorder)(Adjacency(lists), 0)) post[postCount++] = i;
/// assert(pre == [0, 1, 2, 3]);
/// assert(in_ == [1, 0, 3, 2]);
/// assert(post == [1, 3, 2, 0]);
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
/// Params:
///   view = Tree view providing child traversal.
///   root = Root node index of the subtree to count.
///
/// Returns: Node count wrapped in `Nullable!Size`, or empty if depth exceeds `View.maxDepth`.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], []];
/// assert(count(Adjacency(lists), 0).get == 3);
/// assert(count(Adjacency(lists), 1).get == 1);
/// ---
std.typecons.Nullable!Size count(View, I)(View view, I root) if (is(I : View.Index)) {
	auto walker = walk(view, root);
	size_t nodeCount = 0;
	foreach (step; walker)
		if (step.event == Event.enter) ++nodeCount;
	return walker.status == Status.ok ? typeof(return)(Size(nodeCount)) : typeof(return).init;
}

/// How far below `root` its deepest node lies, 0 for a leaf; empty if that is deeper than `View.maxDepth`.
///
/// Params:
///   view = Tree view providing child traversal.
///   root = Root node index of the subtree to measure.
///
/// Returns: Subtree height wrapped in `Nullable!Size`, or empty if depth exceeds `View.maxDepth`.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], [2], []];
/// assert(height(Adjacency(lists), 0).get == 2);
/// assert(height(Adjacency(lists), 2).get == 0);
/// ---
std.typecons.Nullable!Size height(View, I)(View view, I root) if (is(I : View.Index)) {
	auto walker = walk(view, root);
	size_t deepest = 0;
	foreach (step; walker)
		if (step.depth > deepest) deepest = step.depth;
	return walker.status == Status.ok ? typeof(return)(Size(deepest)) : typeof(return).init;
}

/// The first node under `root`, in preorder and `root` included, for which `predicate(index)` holds; empty if none within `View.maxDepth` does.
///
/// Params:
///   predicate = Unary predicate tested on each node index in preorder.
///   view = Tree view providing child traversal.
///   root = Root node index where the search starts.
///
/// Returns: First matching node index, or an empty `Nullable` if none matched.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1, 2], [], []];
/// assert(find!(node => node > 1)(Adjacency(lists), 0).get == 2);
/// assert(find!(node => node > 5)(Adjacency(lists), 0).isNull);
/// ---
std.typecons.Nullable!(View.Index) find(alias predicate, View, I)(View view, I root) if (is(I : View.Index)) {
	foreach (i; nodes!(Order.preorder)(view, root))
		if (predicate(i)) return typeof(return)(i);
	return typeof(return).init;
}

/// The ancestors of `index`, nearest first, `index` excluded.
///
/// Params:
///   view = Tree view supporting `parent`.
///   index = Node whose ancestors are wanted.
///
/// Returns: Input range yielding `index`'s ancestors from nearest to farthest.
///
/// Examples:
/// ---
/// static immutable uint[] parents = [Parents.noParent, 0, 1];
/// uint[2] up;
/// size_t filled = 0;
/// foreach (ancestor; ancestors(Parents(parents), 2)) up[filled++] = ancestor;
/// assert(up == [1, 0]);
/// ---
Ancestors!View ancestors(View, I)(View view, I index) if (is(I : View.Index)) {
	return Ancestors!View(view, view.parent(index), View.maxDepth + 1);
}

/// How many ancestors `index` has: 0 for a root.
///
/// Params:
///   view = Tree view supporting `parent`.
///   index = Node whose depth is wanted.
///
/// Returns: Number of ancestors above `index` (0 for a root).
///
/// Examples:
/// ---
/// static immutable uint[] parents = [Parents.noParent, 0, 1];
/// assert(depthOf(Parents(parents), 2) == 2);
/// assert(depthOf(Parents(parents), 0) == 0);
/// ---
size_t depthOf(View, I)(View view, I index) if (is(I : View.Index)) {
	size_t depth = 0;
	foreach (_; ancestors(view, index))
		++depth;
	return depth;
}

/// Whether `ancestor` is an ancestor of `index`; a node is not its own.
///
/// Params:
///   view = Tree view supporting `parent`.
///   ancestor = Candidate ancestor node index.
///   index = Node whose ancestry is tested.
///
/// Returns: True if `ancestor` is a strict ancestor of `index`.
///
/// Examples:
/// ---
/// static immutable uint[] parents = [Parents.noParent, 0, 1];
/// assert(isAncestor(Parents(parents), 0, 2));
/// assert(!isAncestor(Parents(parents), 2, 0));
/// assert(!isAncestor(Parents(parents), 1, 1));
/// ---
bool isAncestor(View, I, J)(View view, I ancestor, J index) if (is(I : View.Index) && is(J : View.Index)) {
	foreach (above; ancestors(view, index))
		if (above == ancestor) return true;
	return false;
}


// --- comparing and checking --------------------------------------------------

/// Whether the trees under `firstRoot` through `firstView` and `secondRoot` through `secondView` have the same shape, with `nodesEqual(firstIndex, secondIndex)` holding for each pair of nodes in the same place.
/// The views may store their trees differently.
/// Empty if a node lies deeper than its view's `maxDepth` before the trees are found to differ.
///
/// Params:
///   nodesEqual = Binary predicate comparing corresponding node indices from `firstView` and `secondView`.
///   firstView = First tree view.
///   firstRoot = Root node index in `firstView`.
///   secondView = Second tree view.
///   secondRoot = Root node index in `secondView`.
///
/// Returns: `Match` result, or an empty `Nullable` if either tree exceeds `maxDepth`.
///
/// Examples:
/// ---
/// static immutable uint[][] first = [[1], []], second = [[], [0]];
/// assert(equal!((firstNode, secondNode) => true)(Adjacency(first), 0, Adjacency(second), 1).get);
/// assert(!equal!((firstNode, secondNode) => firstNode == secondNode)(Adjacency(first), 0, Adjacency(second), 1).get);
/// ---
std.typecons.Nullable!Match equal(alias nodesEqual, A, I, B, J)(A firstView, I firstRoot, B secondView, J secondRoot) if (is(I : A.Index) && is(J : B.Index)) {
	auto firstWalk = walk(firstView, firstRoot);
	auto secondWalk = walk(secondView, secondRoot);
	while (!firstWalk.empty && !secondWalk.empty) {
		immutable first = firstWalk.front;
		immutable second = secondWalk.front;
		if (first.event != second.event || first.depth != second.depth) return typeof(return)(Match(false));
		if (first.event == Event.enter && !nodesEqual(first.index, second.index)) return typeof(return)(Match(false));
		firstWalk.popFront();
		secondWalk.popFront();
	}
	if (firstWalk.status != Status.ok || secondWalk.status != Status.ok) return typeof(return).init;
	return typeof(return)(Match(firstWalk.empty && secondWalk.empty));
}

/// Whether the tree under `root` is one: no node lies deeper than `View.maxDepth`, which a cycle would, and, where the view names parents, each node's parent is the node listing it.
/// Shared children are caught only through parents, so a view without them is checked for depth alone.
///
/// Params:
///   view = Tree view to validate.
///   root = Root node index of the subtree to validate.
///
/// Returns: True if the subtree is within `maxDepth` and parent links are consistent.
///
/// Examples:
/// ---
/// static immutable uint[][] lists = [[1], []], cycle = [[0]];
/// assert(validateInvariants(Adjacency(lists), 0));
/// assert(!validateInvariants(Adjacency(cycle), 0));
/// ---
bool validateInvariants(View, I)(View view, I root) if (is(I : View.Index)) {
	auto walker = walk(view, root);
	foreach (step; walker) {
		static if (hasParent!View) {
			if (step.event != Event.enter || step.depth == 0) continue;
			if (view.parent(step.index) != openAt(walker, step.depth - 1)) return false;
		}
	}
	return walker.status == Status.ok;
}



// --- copying and removing ----------------------------------------------------

/// Removes `root` and every node under it, leaves first, through `view.removeNode`.
/// Asserts the tree is within `View.maxDepth`, since a view that can remove nodes is one a program built.
///
/// Params:
///   view = Mutable tree view supporting `parent` and `removeNode`.
///   root = Root node index of the subtree to remove.
///
/// Examples:
/// ---
/// // See the module's tests for a view that can remove nodes.
/// static assert(!__traits(compiles, removeSubtree(Adjacency.init, 0)));
/// ---
void removeSubtree(View, I)(View view, I root) if (is(I : View.Index)) {
	static assert(canRemove!View, "a view that cannot remove a leaf or name a parent");

	View.Index at = root;
	size_t depth = 0;
	for (;;) {
		typeof(childrenOf(view, at)) children;
		children = childrenOf(view, at);
		if (!children.empty) {
			++depth;
			assert(depth <= View.maxDepth, "a tree deeper than maxDepth");
			at = children.front;
			continue;
		}
		if (depth == 0) {
			assert(at == root, "climbed out of the subtree");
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
/// `from` and `to` may store their trees differently, but must not view the same storage: appending through `to` may move the children the walk through `from` holds.
///
/// Params:
///   convert = Conversion callable mapping a source node index to destination payload.
///   from = Source tree view.
///   root = Root node index in `from` to copy.
///   to = Destination tree view supporting `appendChild` and `removeNode`, over storage `from` does not view.
///   parent = Parent node index in `to` receiving the copied subtree.
///
/// Returns: Root index of the copied subtree in `to`, or an empty `Nullable` on refusal or depth overflow.
///
/// Examples:
/// ---
/// // See the module's tests for a view that can append and remove nodes.
/// static assert(!__traits(compiles, copySubtree!(node => node)(Adjacency.init, 0, Adjacency.init, 0)));
/// ---
std.typecons.Nullable!(To.Index) copySubtree(alias convert, From, I, To, J)(From from, I root, To to, J parent) if (is(I : From.Index) && is(J : To.Index)) {
	static assert(canRemove!To, "a destination that cannot remove what a refused copy began");

	To.Index[From.maxDepth + 1] made;
	auto walker = walk(from, root);
	foreach (step; walker) {
		if (step.event != Event.enter) continue;
		typeof(to.appendChild(parent, convert(step.index))) child;
		child = to.appendChild(step.depth == 0 ? parent : made[step.depth - 1], convert(step.index));
		if (child.isNull) {
			if (step.depth > 0) removeSubtree(to, made[0]);
			return typeof(return).init;
		}
		made[step.depth] = child.get;
	}
	if (walker.status != Status.ok) {
		removeSubtree(to, made[0]);
		return typeof(return).init;
	}
	return typeof(return)(made[0]);
}


// --- balanced binary trees ---------------------------------------------------

/// Combines non-empty subtrees `left` and `right`, whose heights differ by at most 2, rotating them into AVL balance through `view.makeBinaryNode`.
/// Consumes both subtrees when `View` is ref-counted, and returns an empty `Nullable` if `makeBinaryNode` refuses.
///
/// Params:
///   view = AVL tree view providing `makeBinaryNode`.
///   left = Non-empty left subtree root.
///   right = Non-empty right subtree root.
///
/// Returns: Balanced subtree root (or empty `Nullable` if `makeBinaryNode` refused).
///
/// Examples:
/// ---
/// static assert(!__traits(compiles, balance(Adjacency.init, 0, 0)));
/// ---
MakeResult!View balance(View, I)(auto ref View view, I left, I right) if (isAvlView!View && is(I : View.Index)) {
	assert(left != emptyNodeOf!View, "the left subtree must not be empty");
	assert(right != emptyNodeOf!View, "the right subtree must not be empty");

	immutable leftHeight = heightOf(view, left);
	immutable rightHeight = heightOf(view, right);
	assert((leftHeight > rightHeight ? leftHeight - rightHeight : rightHeight - leftHeight) <= 2, "the subtrees' heights differ by at most 2");
	if (rightHeight > leftHeight + 1) return rotateLeft(view, left, right);
	if (leftHeight > rightHeight + 1) return rotateRight(view, left, right);
	return view.makeBinaryNode(left, right);
}

// bounded: maxDepthOf!View
/// The AVL-balanced concatenation of `before` and `after`, either of which may be empty.
/// Consumes both subtrees when `View` is ref-counted, and returns an empty `Nullable` if `makeBinaryNode` refuses.
///
/// Params:
///   view = AVL tree view providing `makeBinaryNode`.
///   before = Left subtree root (may be empty).
///   after = Right subtree root (may be empty).
///
/// Returns: Balanced concatenation root (or empty `Nullable` if `makeBinaryNode` refused).
///
/// Examples:
/// ---
/// static assert(!__traits(compiles, join(Adjacency.init, 0, 0)));
/// ---
MakeResult!View join(View, I)(auto ref View view, I before, I after) if (isAvlView!View && is(I : View.Index)) {
	if (before == emptyNodeOf!View) return wrapResult!View(after);
	if (after == emptyNodeOf!View) return wrapResult!View(before);
	assert(heightOf(view, before) <= maxDepthOf!View, "tree `before` is no taller than the view's maxDepth");
	assert(heightOf(view, after) <= maxDepthOf!View, "tree `after` is no taller than the view's maxDepth");

	immutable beforeHeight = heightOf(view, before);
	immutable afterHeight = heightOf(view, after);
	if (beforeHeight > afterHeight + 1) {
		auto left = leftOf(view, before);
		auto right = rightOf(view, before);
		retainNode(view, left);
		retainNode(view, right);
		releaseNode(view, before);
		auto joined = join(view, right, after);
		static if (isFallibleAvl!View) {
			if (joined.isNull) {
				releaseNode(view, left);
				return typeof(return).init;
			}
			return balance(view, left, joined.get);
		} else {
			return balance(view, left, joined);
		}
	}
	if (afterHeight > beforeHeight + 1) {
		auto left = leftOf(view, after);
		auto right = rightOf(view, after);
		retainNode(view, left);
		retainNode(view, right);
		releaseNode(view, after);
		auto joined = join(view, before, left);
		static if (isFallibleAvl!View) {
			if (joined.isNull) {
				releaseNode(view, right);
				return typeof(return).init;
			}
			return balance(view, joined.get, right);
		} else {
			return balance(view, joined, right);
		}
	}
	return view.makeBinaryNode(before, after);
}

// bounded: maxDepthOf!View
/// Cuts `root` at cumulative weight `at`, which must fall on a leaf boundary, returning the left and right halves while borrowing `root`.
/// Returns an empty `Nullable` if `makeBinaryNode` refuses, releasing everything it built.
///
/// Params:
///   view = Weighted AVL tree view.
///   root = Root node of the subtree to split.
///   at = Total weight of the leaves the left half takes; it must fall between two leaves.
///
/// Returns: `Split` holding left and right halves (or empty `Nullable` on refusal).
///
/// Examples:
/// ---
/// static assert(!__traits(compiles, split(Adjacency.init, 0, 0)));
/// ---
SplitResult!View split(View, I)(auto ref View view, I root, size_t at) if (hasWeight!View && is(I : View.Index)) {
	if (root == emptyNodeOf!View || at == 0) {
		retainNode(view, root);
		return wrapSplit!View(emptyNodeOf!View, root);
	}
	if (at >= view.weight(root)) {
		retainNode(view, root);
		return wrapSplit!View(root, emptyNodeOf!View);
	}
	assert(leftOf(view, root) != emptyNodeOf!View, "cut inside a leaf");
	assert(heightOf(view, root) <= maxDepthOf!View, "the tree is no taller than the view's maxDepth");

	auto leftChild = leftOf(view, root);
	auto rightChild = rightOf(view, root);
	immutable leftWeight = view.weight(leftChild);
	auto halves = at <= leftWeight
		? splitLeft(view, leftChild, rightChild, at)
		: splitRight(view, leftChild, rightChild, at - leftWeight);
	static if (isFallibleAvl!View) {
		if (halves.isNull) return halves;
	}

	assert(weightOf(view, splitOf!View(halves).left) == at, "the left half weighs exactly at");
	assert(weightOf(view, splitOf!View(halves).right) == view.weight(root) - at, "the right half weighs the rest");
	return halves;
}


// --- helpers -----------------------------------------------------------------

private enum bool hasBinaryLinks(View) = is(typeof((ref View view, View.Index index) {
	View.Index left = view.left(index);
	View.Index right = view.right(index);
}));

private enum bool namesParents(View) = is(typeof({ View view = View.init; return view.parent(View.Index.init); }()) : View.Index);

private enum bool weighs(View) = is(typeof({ View view = View.init; return view.weight(View.Index.init); }()) : size_t);

private template makesBinaryNodes(View) {
	static if (is(typeof({ View view = View.init; return view.makeBinaryNode(View.Index.init, View.Index.init); }()) Made))
		enum bool makesBinaryNodes = is(Made : View.Index) || is(Made : std.typecons.Nullable!(View.Index));
	else
		enum bool makesBinaryNodes = false;
}

private template maxDepthOf(View) {
	static if (is(typeof(View.maxDepth) : size_t))
		enum size_t maxDepthOf = View.maxDepth;
	else
		enum size_t maxDepthOf = maxAvlDepth;
}

private template emptyNodeOf(View) {
	static if (is(typeof(View.emptyNode) : View.Index))
		enum View.Index emptyNodeOf = View.emptyNode;
	else
		enum View.Index emptyNodeOf = View.Index.init;
}

private alias MakeResult(View) = typeof({ View view = View.init; return view.makeBinaryNode(View.Index.init, View.Index.init); }());

private enum bool isFallibleAvl(View) = is(MakeResult!View == std.typecons.Nullable!(View.Index));

private template SplitResult(View) {
	static if (isFallibleAvl!View)
		alias SplitResult = std.typecons.Nullable!(Split!(View.Index));
	else
		alias SplitResult = Split!(View.Index);
}

private MakeResult!View wrapResult(View, I)(I node) if (is(I : View.Index)) {
	static if (isFallibleAvl!View) {
		return std.typecons.Nullable!(View.Index)(node);
	} else {
		return node;
	}
}

private SplitResult!View wrapSplit(View, I)(I left, I right) if (is(I : View.Index)) {
	static if (isFallibleAvl!View) {
		return std.typecons.Nullable!(Split!(View.Index))(Split!(View.Index)(left, right));
	} else {
		return Split!(View.Index)(left, right);
	}
}

// The halves a non-empty `SplitResult` holds.
private Split!(View.Index) splitOf(View)(SplitResult!View result) {
	static if (isFallibleAvl!View) {
		assert(!result.isNull, "only a split that succeeded has halves");
		return result.get;
	} else {
		return result;
	}
}

// The weight of `node`, 0 for the empty node.
private size_t weightOf(View, I)(auto ref View view, I node) {
	return node == emptyNodeOf!View ? 0 : view.weight(node);
}

// Rebalances `left` against a `right` two levels taller, consuming both.
private MakeResult!View rotateLeft(View, I)(auto ref View view, I left, I right) {
	auto inner = leftOf(view, right);
	auto outer = rightOf(view, right);
	retainNode(view, inner);
	retainNode(view, outer);
	releaseNode(view, right);
	if (heightOf(view, outer) >= heightOf(view, inner)) return makeBinary(view, makeBinary(view, left, inner), outer);

	auto innerLeft = leftOf(view, inner);
	auto innerRight = rightOf(view, inner);
	retainNode(view, innerLeft);
	retainNode(view, innerRight);
	releaseNode(view, inner);
	return makeBinary(view, makeBinary(view, left, innerLeft), makeBinary(view, innerRight, outer));
}

// Rebalances a `left` two levels taller against `right`, consuming both.
private MakeResult!View rotateRight(View, I)(auto ref View view, I left, I right) {
	auto outer = leftOf(view, left);
	auto inner = rightOf(view, left);
	retainNode(view, outer);
	retainNode(view, inner);
	releaseNode(view, left);
	if (heightOf(view, outer) >= heightOf(view, inner)) return makeBinary(view, outer, makeBinary(view, inner, right));

	auto innerLeft = leftOf(view, inner);
	auto innerRight = rightOf(view, inner);
	retainNode(view, innerLeft);
	retainNode(view, innerRight);
	releaseNode(view, inner);
	return makeBinary(view, makeBinary(view, outer, innerLeft), makeBinary(view, innerRight, right));
}

// bounded: maxDepthOf!View, through `split`
// Splits `leftChild` at `at` and joins its right half to `rightChild`; empty, having released what it built, on refusal.
private SplitResult!View splitLeft(View, I)(auto ref View view, I leftChild, I rightChild, size_t at) {
	SplitResult!View below;
	below = split(view, leftChild, at);
	static if (isFallibleAvl!View) {
		if (below.isNull) return typeof(return).init;
	}
	retainNode(view, rightChild);
	MakeResult!View joined;
	joined = join(view, splitOf!View(below).right, rightChild);
	static if (isFallibleAvl!View) {
		if (joined.isNull) {
			releaseNode(view, splitOf!View(below).left);
			return typeof(return).init;
		}
		return wrapSplit!View(splitOf!View(below).left, joined.get);
	} else {
		return wrapSplit!View(splitOf!View(below).left, joined);
	}
}

// bounded: maxDepthOf!View, through `split`
// Splits `rightChild` at `at` and joins `leftChild` to its left half; empty, having released what it built, on refusal.
private SplitResult!View splitRight(View, I)(auto ref View view, I leftChild, I rightChild, size_t at) {
	SplitResult!View below;
	below = split(view, rightChild, at);
	static if (isFallibleAvl!View) {
		if (below.isNull) return typeof(return).init;
	}
	retainNode(view, leftChild);
	MakeResult!View joined;
	joined = join(view, leftChild, splitOf!View(below).left);
	static if (isFallibleAvl!View) {
		if (joined.isNull) {
			releaseNode(view, splitOf!View(below).right);
			return typeof(return).init;
		}
		return wrapSplit!View(joined.get, splitOf!View(below).right);
	} else {
		return wrapSplit!View(joined, splitOf!View(below).right);
	}
}

private View.Index leftOf(View, I)(auto ref View view, I i) if (is(I : View.Index)) {
	static if (hasBinaryLinks!View) {
		return view.left(i);
	} else {
		auto children = childrenOf(view, i);
		return children.empty ? emptyNodeOf!View : children.front;
	}
}

private View.Index rightOf(View, I)(auto ref View view, I i) if (is(I : View.Index)) {
	static if (hasBinaryLinks!View) {
		return view.right(i);
	} else {
		auto children = childrenOf(view, i);
		if (children.empty) return emptyNodeOf!View;
		children.popFront();
		return children.empty ? emptyNodeOf!View : children.front;
	}
}

private enum bool hasHeight(View) = is(typeof({ View view = View.init; return view.height(View.Index.init); }()) : size_t);

private size_t heightOf(View, I)(auto ref View view, I i) if (is(I : View.Index)) {
	static if (hasHeight!View) {
		return view.height(i);
	} else {
		const measured = height(view, i);
		assert(!measured.isNull, "a node of an AVL view lies within its maxDepth");
		return measured.get;
	}
}

private void retainNode(View, I)(auto ref View view, I node) if (is(I : View.Index)) {
	static if (__traits(hasMember, View, "retain")) view.retain(node);
}

private void releaseNode(View, I)(auto ref View view, I node) if (is(I : View.Index)) {
	static if (__traits(hasMember, View, "release")) view.release(node);
}

private void releaseMaybe(View, X)(auto ref View view, X value) {
	static if (is(X == std.typecons.Nullable!(View.Index))) {
		if (!value.isNull) releaseNode(view, value.get);
	} else {
		releaseNode(view, value);
	}
}

// A binary node of `left` and `right`; if either is empty from a refusal, the result is empty and the other released.
private MakeResult!View makeBinary(View, A, B)(auto ref View view, A left, B right) {
	View.Index leftIndex;
	static if (is(A == std.typecons.Nullable!(View.Index))) {
		if (left.isNull) {
			releaseMaybe!View(view, right);
			return typeof(return).init;
		}
		leftIndex = left.get;
	} else {
		leftIndex = left;
	}
	View.Index rightIndex;
	static if (is(B == std.typecons.Nullable!(View.Index))) {
		if (right.isNull) {
			releaseNode(view, leftIndex);
			return typeof(return).init;
		}
		rightIndex = right.get;
	} else {
		rightIndex = right;
	}
	return view.makeBinaryNode(leftIndex, rightIndex);
}

// A slice as a range, so a frame steps through either the same way.
private struct Each(E) {
	E[] items;
	bool empty() const { return items.length == 0; }
	E front() { return items[0]; }
	void popFront() { items = items[1 .. $]; }
}

// A binary node's non-empty children as a range for `Walk`.
private struct BinaryChildren(View) {
	View.Index first, second;
	bool empty() const { return first == emptyNodeOf!View; }
	View.Index front() { return first; }

	void popFront() {
		first = second;
		second = emptyNodeOf!View;
	}
}

private template ChildrenOf(View) {
	static if (__traits(hasMember, View, "children")) {
		alias Given = typeof(View.init.children(View.Index.init));
		static if (is(Given == E[], E))
			alias ChildrenOf = Each!E;
		else
			alias ChildrenOf = Given;
	} else {
		alias ChildrenOf = BinaryChildren!View;
	}
}

private ChildrenOf!View childrenOf(View, I)(ref View view, I i) if (is(I : View.Index)) {
	static if (__traits(hasMember, View, "children")) {
		static if (is(ChildrenOf!View == Each!E, E)) {
			return ChildrenOf!View(view.children(i));
		} else {
			return view.children(i);
		}
	} else {
		auto left = view.left(i);
		auto right = view.right(i);
		return left == emptyNodeOf!View ? BinaryChildren!View(right, emptyNodeOf!View) : BinaryChildren!View(left, right);
	}
}

private struct Frame(View) {
	View.Index index;
	ChildrenOf!View rest;
	size_t visited;
}

private void descend(View)(ref Walk!View walker) {
	assert(!walker.frames[walker.open - 1].rest.empty, "descending into no child");

	auto top = &walker.frames[walker.open - 1];
	View.Index child = top.rest.front;
	top.rest.popFront();
	if (walker.open == walker.frames.length) {
		walker.status = Status.tooDeep;
		walker.open = 0;
		return;
	}
	walker.frames[walker.open] = Frame!View(child, childrenOf(walker.view, child), 0);
	++walker.open;
	walker.current = Step!(View.Index)(walker.open - 1, 0, child, Event.enter);
}

private void start(View, I)(ref Walk!View walker, View view, I root) if (is(I : View.Index)) {
	walker.view = view;
	walker.status = Status.ok;
	walker.frames[0] = Frame!View(root, childrenOf(walker.view, root), 0);
	walker.open = 1;
	walker.current = Step!(View.Index)(0, 0, root, Event.enter);
}

private bool keeps(Order order, Index)(Step!Index step) {
	static if (order == Order.preorder) {
		return step.event == Event.enter;
	} else static if (order == Order.postorder) {
		return step.event == Event.leave;
	} else {
		immutable afterFirstChild = step.event == Event.between && step.child == 1;
		immutable leavingAtMostOneChild = step.event == Event.leave && step.child <= 1;
		return afterFirstChild || leavingAtMostOneChild;
	}
}

private void settle(View, Order order)(ref Nodes!(View, order) given) {
	while (!given.walk.empty && !keeps!order(given.walk.current))
		given.walk.popFront();
}


// --- tests -------------------------------------------------------------------

version(unittest) {
	// More grants than any join in these tests needs, so a loop raising them always ends.
	private enum size_t grantLimit = 256;

	// A tree as nodes holding their children, the model the tests check every other view against.
	private struct Model {
		fp.dynarray.DynamicArray!uint parents;
		fp.dynarray.DynamicArray!(fp.dynarray.DynamicArray!uint) lists;
		fp.dynarray.DynamicArray!int payloads;
	}

	private void free(ref Model model) {
		fp.dynarray.free(model.lists);
		fp.dynarray.free(model.parents);
		fp.dynarray.free(model.payloads);
		model = Model.init;
	}

	private struct NodeId {
		uint value;
		alias value this;
	}

	private struct ModelView {
	@nogc nothrow:
		Model* model;
		alias Index = uint;
		enum size_t maxDepth = 5;
		enum uint noParent = uint.max;

		const(uint)[] children(uint i) { return fp.dynarray.slice(model.lists[i]); }
		uint parent(uint i) { return model.parents[i]; }

		std.typecons.Nullable!NodeId appendChild(uint parent, int payload) {
			immutable i = cast(uint) fp.dynarray.size(model.lists);
			fp.dynarray.DynamicArray!uint none;
			if (!fp.dynarray.pushBack(model.lists, none)) return typeof(return).init;
			immutable linked = fp.dynarray.pushBack(model.parents, parent)
				&& fp.dynarray.pushBack(model.payloads, payload)
				&& (parent == noParent || fp.dynarray.pushBack(model.lists[parent], i));
			if (!linked) {
				cast(void) fp.dynarray.resize(model.lists, i);
				cast(void) fp.dynarray.resize(model.parents, i);
				cast(void) fp.dynarray.resize(model.payloads, i);
				return typeof(return).init;
			}
			return typeof(return)(NodeId(i));
		}

		// Leaves the node's slot, so no other index moves.
		void removeNode(uint i) {
			assert(fp.dynarray.size(model.lists[i]) == 0, "only a leaf is removed");

			immutable parentIndex = model.parents[i];
			if (parentIndex != noParent) {
				const(uint)[] siblings = fp.dynarray.slice(model.lists[parentIndex]);
				foreach (position, sibling; siblings) {
					if (sibling != i) continue;
					cast(void) fp.dynarray.removeAt(model.lists[parentIndex], position);
					break;
				}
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
		fp.dynarray.DynamicArray!FlatNode* nodes;
		alias Index = uint;
		enum size_t maxDepth = 5;
		enum uint noParent = uint.max;

		FlatChildren children(uint i) { return FlatChildren(nodes.ptr, i + 1, (*nodes)[i].skip); }
		uint parent(uint i) { return (*nodes)[i].parent; }

		std.typecons.Nullable!NodeId appendChild(uint parent, int payload) {
			immutable at = parent == noParent ? cast(uint) fp.dynarray.size(*nodes) : (*nodes)[parent].skip;
			if (!fp.dynarray.insert(*nodes, at, FlatNode(at + 1, parent, payload))) return typeof(return).init;
			// Nodes after the new one move up by one; of those before it, only its ancestors grow.
			foreach (position, ref node; fp.dynarray.slice(*nodes)) {
				if (position > at) {
					++node.skip;
					if (node.parent != noParent && node.parent >= at) ++node.parent;
					continue;
				}
				immutable ancestorBefore = position < at && parent != noParent && position <= parent && node.skip >= at;
				if (ancestorBefore) ++node.skip;
			}
			return typeof(return)(NodeId(at));
		}

		void removeNode(uint i) {
			assert((*nodes)[i].skip == i + 1, "only a leaf is removed");

			cast(void) fp.dynarray.removeAt(*nodes, i);
			foreach (ref node; fp.dynarray.slice(*nodes)) {
				if (node.skip > i) --node.skip;
				if (node.parent != noParent && node.parent > i) --node.parent;
			}
		}
	}

	// bounded: ModelView.maxDepth, which the tests keep every tree they walk this way within
	private void reference(Order order)(ref Model model, uint i, ref fp.dynarray.DynamicArray!uint out_) {
		const(uint)[] list = fp.dynarray.slice(model.lists[i]);
		static if (order == Order.preorder) assert(fp.dynarray.pushBack(out_, i), "appended element to output array");
		foreach (position, child; list) {
			reference!order(model, child, out_);
			static if (order == Order.inorder) {
				if (position == 0) assert(fp.dynarray.pushBack(out_, i), "appended element to output array");
			}
		}
		static if (order == Order.inorder) {
			if (list.length == 0) assert(fp.dynarray.pushBack(out_, i), "appended element to output array");
		}
		static if (order == Order.postorder) assert(fp.dynarray.pushBack(out_, i), "appended element to output array");
	}

	private void checkOrder(Order order)(ref Model model, uint root) {
		fp.dynarray.DynamicArray!uint expected, got;
		scope(exit) {
			fp.dynarray.free(expected);
			fp.dynarray.free(got);
		}
		reference!order(model, root, expected);
		auto given = nodes!order(ModelView(&model), root);
		foreach (i; given)
			assert(fp.dynarray.pushBack(got, i), "collecting the order succeeds");
		assert(given.walk.status == Status.ok, "the walk stayed within maxDepth");
		assert(fp.dynarray.slice(got) == fp.dynarray.slice(expected), "the order matches the recursive reference");
	}

	// Grows a random tree under one root, no deeper than `deepest`.
	private uint grow(ref Model model, ref fp.algorithms.Random random, size_t size, size_t deepest) {
		auto view = ModelView(&model);
		immutable root = view.appendChild(ModelView.noParent, 0).get;
		foreach (_; 1 .. size) {
			immutable parent = cast(uint) fp.algorithms.randomBelow(random, fp.dynarray.size(model.lists));
			if (depthOf(view, parent) >= deepest) continue;
			assert(!view.appendChild(parent, cast(int) fp.algorithms.randomBelow(random, 4)).isNull, "appending to a small model succeeds");
		}
		return root;
	}
}

@system unittest {
	static immutable uint[][] lists = [[1, 2, 3], [4], [], [], []];
	auto tree = Adjacency(lists);
	static immutable Event[] events = [Event.enter, Event.enter, Event.enter, Event.leave, Event.leave, Event.between, Event.enter, Event.leave, Event.between, Event.enter, Event.leave, Event.leave];
	static immutable size_t[] children = [0, 0, 0, 0, 1, 1, 0, 0, 2, 0, 0, 3];
	size_t stepCount = 0;
	foreach (step; walk(tree, 0)) {
		assert(step.event == events[stepCount], "the walk gives every event in order");
		assert(step.child == children[stepCount], "each step counts the children walked so far");
		++stepCount;
	}
	assert(stepCount == events.length, "the walk gives every step");

	auto walker = walk(tree, 0);
	walker.popFront();
	assert(walker.front.index == 1, "the walk enters the first child");
	skipChildren(walker);
	assert(walker.front.event == Event.leave, "skipping children goes straight to the leave");
	assert(walker.front.child == 0, "a skipped node walked no children");
	walker.popFront();
	assert(walker.front.event == Event.between, "the parent is between its first and second child");
	assert(walker.front.index == 0, "the parent is the node between");
	assert(walker.front.child == 1, "the parent walked one child");

	size_t before = 0;
	foreach (step; walk(tree, 0)) {
		if (step.index == 2) break;
		++before;
	}
	assert(before == 6, "breaking out of a walk stops it where it is");
	assert(count(tree, 0).get == 5, "count counts every node");
}

@system unittest {
	foreach (seed; 0 .. 200) {
		auto random = fp.algorithms.createRandom(seed);
		Model model;
		scope(exit) free(model);
		immutable root = grow(model, random, 1 + fp.algorithms.randomBelow(random, 30), ModelView.maxDepth);
		auto modelView = ModelView(&model);
		assert(validateInvariants(modelView, root), "a grown model is a tree");
		checkOrder!(Order.preorder)(model, root);
		checkOrder!(Order.inorder)(model, root);
		checkOrder!(Order.postorder)(model, root);

		fp.dynarray.DynamicArray!FlatNode flat;
		scope(exit) fp.dynarray.free(flat);
		auto flatView = FlatView(&flat);
		const previous = fp.testing.limitAllocations(fp.algorithms.randomBelow(random, 40));
		auto copied = copySubtree!(node => model.payloads[node])(modelView, root, flatView, FlatView.noParent);
		fp.testing.restoreAllocator(previous);
		if (copied.isNull) {
			assert(fp.dynarray.size(flat) == 0, "a refused copy leaves the destination as it was");
			copied = copySubtree!(node => model.payloads[node])(modelView, root, flatView, FlatView.noParent);
		}
		assert(!copied.isNull, "a copy with allocation allowed succeeds");
		assert(copied.get == 0, "the copy's root is the flat tree's first node");
		assert(validateInvariants(flatView, 0), "the copy is a tree");
		assert(count(flatView, 0).get == count(modelView, root).get, "the copy has every node");
		assert(height(flatView, 0).get == height(modelView, root).get, "the copy has the same height");
		assert(equal!((firstNode, secondNode) => model.payloads[firstNode] == flat[secondNode].payload)(modelView, root, flatView, 0).get, "the copy has the same shape and payloads");
		immutable foundInCopy = !find!(node => flat[node].payload == 3)(flatView, 0).isNull;
		immutable foundInModel = !find!(node => model.payloads[node] == 3)(modelView, root).isNull;
		assert(foundInCopy == foundInModel, "find agrees between the model and its copy");

		immutable last = cast(uint) fp.dynarray.size(flat) - 1;
		assert(depthOf(flatView, last) <= ModelView.maxDepth, "no node lies deeper than maxDepth");
		assert(last == 0 || isAncestor(flatView, 0, last), "the root is every other node's ancestor");
		if (last > 0) {
			immutable parent = flat[last].parent;
			flat[last].parent = last;
			assert(!validateInvariants(flatView, 0), "a node naming itself as parent is caught");
			flat[last].parent = parent;
		}
		flat[last].payload = 9;
		assert(!equal!((firstNode, secondNode) => model.payloads[firstNode] == flat[secondNode].payload)(modelView, root, flatView, 0).get, "a changed payload makes the trees differ");
		assert(equal!((firstNode, secondNode) => true)(modelView, root, flatView, 0).get, "a changed payload leaves the shapes alike");

		// Growing, then removing, the node at preorder position `target` in both keeps them the same shape.
		immutable target = cast(uint) fp.algorithms.randomBelow(random, last + 1);
		uint inModel = root, visited = 0;
		foreach (i; nodes!(Order.preorder)(modelView, root)) {
			if (visited == target) {
				inModel = i;
				break;
			}
			++visited;
		}
		if (depthOf(modelView, inModel) < ModelView.maxDepth) {
			assert(!modelView.appendChild(inModel, 0).isNull, "appending to the model succeeds");
			assert(!flatView.appendChild(target, 0).isNull, "appending to the flat tree succeeds");
			assert(validateInvariants(flatView, 0), "the flat tree stays a tree after an append");
			assert(equal!((firstNode, secondNode) => true)(modelView, root, flatView, 0).get, "appending the same child keeps the shapes alike");
		}
		if (target == 0) continue;
		removeSubtree(modelView, inModel);
		removeSubtree(flatView, target);
		assert(validateInvariants(flatView, 0), "the flat tree stays a tree after a removal");
		assert(validateInvariants(modelView, root), "the model stays a tree after a removal");
		assert(equal!((firstNode, secondNode) => true)(modelView, root, flatView, 0).get, "removing the same subtree keeps the shapes alike");
	}
}

@system unittest {
	Model model;
	scope(exit) free(model);
	auto modelView = ModelView(&model);
	uint at = modelView.appendChild(ModelView.noParent, 0).get;
	immutable root = at;
	foreach (_; 0 .. ModelView.maxDepth + 1)
		at = modelView.appendChild(at, 0).get;
	assert(count(modelView, root).isNull, "count refuses a tree deeper than maxDepth");
	assert(height(modelView, root).isNull, "height refuses a tree deeper than maxDepth");
	assert(!validateInvariants(modelView, root), "a tree deeper than maxDepth fails validation");
	assert(equal!((firstNode, secondNode) => true)(modelView, root, modelView, root).isNull, "comparing too-deep trees gives no answer");
	assert(!equal!((firstNode, secondNode) => true)(modelView, root, modelView, at).get, "trees that differ before the limit compare unequal");
	fp.dynarray.DynamicArray!FlatNode flat;
	scope(exit) fp.dynarray.free(flat);
	assert(copySubtree!(node => 0)(modelView, root, FlatView(&flat), FlatView.noParent).isNull, "copying a too-deep tree fails");
	assert(fp.dynarray.size(flat) == 0, "a failed copy leaves the destination as it was");
	assert(depthOf(modelView, at) == ModelView.maxDepth + 1, "depthOf follows the chain to the root");
	assert(isAncestor(modelView, root, at), "the root is the deepest node's ancestor");
	assert(!isAncestor(modelView, at, root), "the deepest node is not the root's ancestor");

	foreach (granted; 0 .. 3) {
		immutable before = fp.dynarray.size(model.lists);
		const previous = fp.testing.limitAllocations(granted);
		immutable child = modelView.appendChild(root, 0);
		fp.testing.restoreAllocator(previous);
		assert(child.isNull == (fp.dynarray.size(model.lists) == before), "an append either lands whole or not at all");
	}

	static immutable uint[] parents = [Parents.noParent, 0, 0];
	auto table = Parents(parents);
	assert(count(table, 0).get == 1, "a parents-only view walks each node as a leaf");
	assert(depthOf(table, 2) == 1, "a child of the root is at depth 1");
	assert(!isAncestor(table, 1, 2), "a sibling is not an ancestor");
	assert(isAncestor(table, 0, 1), "the root is its child's ancestor");
}

@system unittest {
	static struct AvlNode {
		size_t weight;
		uint left = uint.max, right = uint.max;
		uint height;
	}
	static struct AvlArena {
		fp.dynarray.DynamicArray!AvlNode nodes;
		alias Index = uint;
		enum uint emptyNode = uint.max;

		uint left(uint i) const @nogc nothrow { return nodes[i].left; }
		uint right(uint i) const @nogc nothrow { return nodes[i].right; }
		uint height(uint i) const @nogc nothrow { return nodes[i].height; }
		size_t weight(uint i) const @nogc nothrow { return nodes[i].weight; }

		uint makeLeaf(size_t weight) @nogc nothrow {
			immutable id = cast(uint) fp.dynarray.size(nodes);
			assert(fp.dynarray.pushBack(nodes, AvlNode(weight, emptyNode, emptyNode, 0)), "adding a leaf to the arena succeeds");
			return id;
		}

		uint makeBinaryNode(uint left, uint right) @nogc nothrow {
			immutable leftHeight = nodes[left].height;
			immutable rightHeight = nodes[right].height;
			assert((leftHeight > rightHeight ? leftHeight - rightHeight : rightHeight - leftHeight) <= 1, "a node is made only of balanced children");
			immutable id = cast(uint) fp.dynarray.size(nodes);
			immutable nodeHeight = (leftHeight > rightHeight ? leftHeight : rightHeight) + 1;
			assert(fp.dynarray.pushBack(nodes, AvlNode(nodes[left].weight + nodes[right].weight, left, right, nodeHeight)), "adding a node to the arena succeeds");
			return id;
		}
	}
	static assert(isAvlView!AvlArena, "an arena with makeBinaryNode is an AVL view");
	static assert(hasWeight!AvlArena, "an arena with weight is a weighted view");

	AvlArena arena;
	scope(exit) fp.dynarray.free(arena.nodes);
	uint root = AvlArena.emptyNode;
	foreach (i; 1 .. 65)
		root = join(arena, root, arena.makeLeaf(i));
	assert(arena.weight(root) == 64 * 65 / 2, "joining keeps every leaf's weight");
	assert(arena.height(root) <= 10, "64 joined leaves stay balanced");

	size_t cutWeight = 0;
	foreach (i; 1 .. 21)
		cutWeight += i;
	immutable halves = split(arena, root, cutWeight);
	assert(arena.weight(halves.left) == cutWeight, "the left half weighs the cut");
	assert(arena.weight(halves.right) == 64 * 65 / 2 - cutWeight, "the right half weighs the rest");
	immutable rejoined = join(arena, halves.left, halves.right);
	assert(arena.weight(rejoined) == 64 * 65 / 2, "rejoining restores the weight");
	immutable prepended = join(arena, arena.makeLeaf(100), rejoined);
	assert(arena.weight(prepended) == 64 * 65 / 2 + 100, "prepending adds the leaf's weight");
	assert(arena.height(prepended) <= 10, "prepending keeps the tree balanced");

	// A view whose `makeBinaryNode` may refuse: any refused join reports it, and one granted enough nodes balances as usual.
	static struct FallibleArena {
		AvlArena* arena;
		size_t grants;
		alias Index = uint;
		enum uint emptyNode = uint.max;

		uint left(uint i) const @nogc nothrow { return arena.left(i); }
		uint right(uint i) const @nogc nothrow { return arena.right(i); }
		uint height(uint i) const @nogc nothrow { return arena.height(i); }

		std.typecons.Nullable!uint makeBinaryNode(uint left, uint right) @nogc nothrow {
			if (grants == 0) return typeof(return).init;
			--grants;
			return typeof(return)(arena.makeBinaryNode(left, right));
		}
	}
	static assert(isFallibleAvl!FallibleArena, "a makeBinaryNode returning Nullable makes a fallible view");
	auto random = fp.algorithms.createRandom(7);
	static uint grownTree(ref AvlArena on, ref fp.algorithms.Random random, size_t leaves) {
		uint tree = AvlArena.emptyNode;
		foreach (_; 0 .. leaves) {
			immutable leaf = on.makeLeaf(1);
			tree = fp.algorithms.randomChance(random, 1, 2) ? join(on, tree, leaf) : join(on, leaf, tree);
		}
		return tree;
	}
	auto fallible = FallibleArena(&arena);
	foreach (round; 0 .. 60) {
		immutable small = grownTree(arena, random, 1 + fp.algorithms.randomBelow(random, 6));
		immutable large = grownTree(arena, random, 8 + fp.algorithms.randomBelow(random, 40));
		immutable smallFirst = round % 2 == 0;
		bool joinedOnce = false;
		foreach (grants; 0 .. grantLimit) {
			fallible.grants = grants;
			auto joined = smallFirst ? join(fallible, small, large) : join(fallible, large, small);
			if (joined.isNull) continue;
			assert(arena.weight(joined.get) == arena.weight(small) + arena.weight(large), "a granted join keeps both weights");
			assert(height(fallible, joined.get).get == arena.height(joined.get), "a granted join records its true height");
			joinedOnce = true;
			break;
		}
		assert(joinedOnce, "some number of grants let the join through");
	}

	// Minimal 3-member AVL view: Index, children, and makeBinaryNode only (no maxDepth, left/right, height, or emptyNode).
	static struct MinimalNode {
		uint[2] children;
		ubyte count;
	}
	static struct MinimalView {
		fp.dynarray.DynamicArray!MinimalNode nodes;
		alias Index = uint;

		const(uint)[] children(uint i) const @nogc nothrow { return nodes[i].children[0 .. nodes[i].count]; }

		uint makeBinaryNode(uint left, uint right) @nogc nothrow {
			immutable id = cast(uint) fp.dynarray.size(nodes);
			assert(fp.dynarray.pushBack(nodes, MinimalNode([left, right], 2)), "adding a node succeeds");
			return id;
		}
	}
	static assert(isAvlView!MinimalView, "children and makeBinaryNode are enough for an AVL view");

	MinimalView minimal;
	scope(exit) fp.dynarray.free(minimal.nodes);
	// Slot 0 is the empty node, `uint.init`.
	assert(fp.dynarray.pushBack(minimal.nodes, MinimalNode.init), "reserving the empty node succeeds");
	uint minimalRoot = 0;
	foreach (_; 0 .. 16) {
		immutable leaf = cast(uint) fp.dynarray.size(minimal.nodes);
		assert(fp.dynarray.pushBack(minimal.nodes, MinimalNode.init), "adding a leaf succeeds");
		minimalRoot = join(minimal, minimalRoot, leaf);
	}
	assert(height(minimal, minimalRoot).get <= 5, "16 joined leaves stay balanced without stored heights");
}
