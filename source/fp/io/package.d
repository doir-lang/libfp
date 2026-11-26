/// Input and output, in `fp.io.descriptor` (raw descriptors and pipes).
/// Importing `fp.io` re-exports it.
///
/// Examples:
/// ---
/// auto descriptor = openFile("dub.json");
/// assert(!descriptor.isNull);
/// assert(close(descriptor.get));
/// ---
module fp.io;

public import fp.io.descriptor;
