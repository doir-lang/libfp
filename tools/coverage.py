#!/usr/bin/env python3
"""Measures per-module unit test coverage.
-cov needs druntime, so this builds the same tests as plain D rather than -betterC.

Usage: tools/coverage.py [-v]    (-v lists the uncovered lines; set DC to use a compiler other than ldc2)
"""
import glob, os, re, shutil, subprocess, sys

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
out = os.path.join('bin', 'coverage')
compiler = os.environ.get('DC', 'ldc2')
executable = os.path.join(out, 'libfp-coverage' + ('.exe' if os.name == 'nt' else ''))
prefix = 'source-'


def describe(*flags):
	"""One `dub describe` query, as a list of non-empty lines."""
	result = subprocess.run(['dub', 'describe', *flags, '-c', 'unittest', '--compiler=' + compiler],
		cwd=root, capture_output=True, text=True)
	if result.returncode != 0:
		sys.exit(result.stdout + result.stderr)
	return [line.strip() for line in result.stdout.splitlines() if line.strip()]


def relative_to_root(path):
	"""-cov names each .lst after the source path it was given, so libfp's own paths go relative to the root: identical names on every platform."""
	path = os.path.normpath(path)
	try:
		inside = os.path.commonpath([root, os.path.abspath(path)]) == root
	except ValueError:
		# Windows raises this for paths on different drives, which cannot share a root.
		inside = False
	return os.path.relpath(path, root) if inside else path


def build_and_run():
	"""Builds the unittests as plain D with -cov and runs them from the root, leaving the listings in bin/coverage; exits if the build or a test fails."""
	import_paths = [relative_to_root(path) for path in describe('--import-paths')]
	sources = [relative_to_root(path) for path in describe('--data=source-files', '--data-list')]
	if not import_paths or not sources:
		sys.exit("coverage.py: 'dub describe' produced nothing; cannot build.")

	# dub lists only libfp's own modules; dependencies (the absolute import paths) must be compiled in too, or they won't link.
	for path in import_paths:
		if os.path.isabs(path):
			sources += sorted(glob.glob(os.path.join(path, '**', '*.d'), recursive=True))

	shutil.rmtree(os.path.join(root, out), ignore_errors=True)
	os.makedirs(os.path.join(root, out))

	# LDC and DMD spell the version flag differently; DMD must read the sources for fp.pointer's static assert to be its error.
	version_flag = '-version=' if 'dmd' in os.path.basename(compiler) else '-d-version='
	# Plain -cov, not -cov=ctfe: nothing here is built during compilation, so counting CTFE would credit lines no test ran.
	# -checkaction=C makes a failed assert abort, as in the -betterC tests, so `fp.testing.aborts` catches it.
	lflags = [('-L' + flag) for flag in describe('--data=lflags', '--data-list')]
	libs = [('-L-l' + lib) for lib in describe('--data=libs', '--data-list')]
	command = [compiler, '-cov', '-g', '-unittest', '-checkaction=C', version_flag + 'LibfpCoverage', *('-I' + path for path in import_paths),
		*sources, *lflags, *libs, '-of=' + executable]
	if subprocess.run(command, cwd=root).returncode != 0:
		sys.exit(1)

	# --DRT-testmode lets druntime reach main.
	# Run from the root: -cov reopens sources by their relative paths; `dstpath` puts listings in `bin/`.
	run = subprocess.run([os.path.join(root, executable), '--DRT-testmode=run-main', '--DRT-covopt=dstpath:' + out + ' merge:0'],
		cwd=root, capture_output=True, text=True)
	with open(os.path.join(root, out, 'run.log'), 'w') as log:
		log.write(run.stdout + run.stderr)
	if run.returncode != 0:
		sys.exit(run.stdout + run.stderr)


def read_listings():
	"""Maps each libfp source to {line: (hits, text)}; a line with no entry was compiled out, so it is not code."""
	files = {}
	for listing in sorted(glob.glob(os.path.join(root, out, prefix + '*.lst'))):
		name = os.path.basename(listing)[len(prefix):-len('.lst')]
		counts = files.setdefault('source/' + name.replace('-', '/') + '.d', {})
		with open(listing, encoding='utf-8', errors='replace') as listing_file:
			for number, line in enumerate(listing_file, 1):
				hits, bar, text = line.rstrip('\n').partition('|')
				if not bar or not re.fullmatch(r'\d+', hits.strip()):
					continue
				# A source can appear in more than one listing; any one running a line covers it.
				before = counts.get(number, (-1, text))[0]
				counts[number] = (max(before, int(hits)), text)
	return files


def report(files, verbose):
	"""Prints each file's coverage and the total, and every uncovered line if `verbose`."""
	all_covered = all_total = 0
	for name, counts in files.items():
		missed = sorted(number for number, (hits, _) in counts.items() if hits == 0)
		total = len(counts)
		covered = total - len(missed)
		if total == 0:
			# "n/a" rather than 100%: a file with no counters has not been measured, let alone covered.
			print(f'{name:<40} {"n/a":>6}')
		else:
			flag = f'   <-- {len(missed)} uncovered' if missed else ''
			print(f'{name:<40} {100 * covered / total:6.2f}%  ({covered}/{total}){flag}')
		if verbose:
			for number in missed:
				print(f'      {number:5}: {counts[number][1]}')
		all_covered += covered
		all_total += total
	print('-' * 70)
	percent = 100 * all_covered / all_total if all_total else 100
	print(f'{"TOTAL":<40} {percent:6.2f}%  ({all_covered}/{all_total})')


def main():
	"""Builds and runs the tests with coverage, then reports it, listing uncovered lines with `-v`."""
	build_and_run()
	report(read_listings(), '-v' in sys.argv[1:])


if __name__ == '__main__':
	main()
