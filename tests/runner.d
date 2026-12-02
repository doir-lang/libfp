module runner;


private alias modules = imported!"std.meta".AliasSeq!(
	"fp.pointer",
	"fp.lifecycle",
	"fp.dynarray",
	"fp.pagedarray",
	"fp.algorithms",
	"fp.algorithms.diff",
	"fp.algorithms.hash",
	"fp.algorithms.random",
	"fp.algorithms.search",
	"fp.algorithms.sort",
	"fp.hashtable",
	"fp.string",
	"fp.string.ascii",
	"fp.string.numbers",
	"fp.string.utf",
	"fp.io.console",
	"fp.io.descriptor",
	"fp.io.file",
	"fp.io.library",
	"fp.io.reader",
	"fp.rope",
	"fp.tree",
	"fp.testing",
);

private int runEveryTest() {
	cast(void) imported!"fp.testing".runTests!modules("libfp");
	return 0;
}

version(LibfpCoverage) {
	shared static this() {
		static import core.runtime;
		core.runtime.Runtime.extendedModuleUnitTester = () => core.runtime.UnitTestResult(0, 0, true, false);
	}

	int main() { return runEveryTest(); }
} else
	extern(C) int main() { return runEveryTest(); }
