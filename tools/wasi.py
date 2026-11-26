#!/usr/bin/env python3
"""Builds the unittests for wasm32-wasi with threads and runs them in a browser, or headlessly under Node, through @bjorn3/browser_wasi_shim's WASI and @emnapi/wasi-threads.

The build links against a wasi-sdk sysroot and compiler-rt builtins, downloaded once into bin/wasi-sdk unless WASI_SYSROOT and WASI_BUILTINS name local copies.
It links with `wasm-ld` from PATH (or WASM_LD), falling back to LDC's internal linker.

Usage:
  tools/wasi.py            build bin/wasi/libfp-tests.wasm and the page that runs it
  tools/wasi.py --serve    ... then serve bin/wasi on http://localhost:8000 to open in a browser
  tools/wasi.py --node     ... then run the same page script under Node, exiting with the tests' status
"""
import argparse, functools, glob, http.server, os, shutil, subprocess, sys, tarfile, urllib.request

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
out = os.path.join(root, 'bin', 'wasi')
sdk = os.path.join(root, 'bin', 'wasi-sdk')
page = os.path.join(root, 'tests', 'wasi')
compiler = os.environ.get('DC', 'ldc2')
wasm = os.path.join(out, 'libfp-tests.wasm')

sdk_version = '34'
release = f'https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-{sdk_version}/'
target = 'wasm32-wasip1-threads'
# Must match maximumPages in tests/wasi/main.mjs, which creates the shared memory the module imports.
maximum_memory = 16384 * 65536
packages = ['@bjorn3/browser_wasi_shim@0.4.2', '@emnapi/wasi-threads@2.2.0']


def fetch(name):
	"""Downloads and unpacks a wasi-sdk release archive into bin/wasi-sdk, unless already there, and returns where it unpacked."""
	destination = os.path.join(sdk, name)
	if not os.path.isdir(destination):
		os.makedirs(sdk, exist_ok=True)
		archive = destination + '.tar.gz'
		print(f'downloading {name}', file=sys.stderr)
		urllib.request.urlretrieve(release + name + '.tar.gz', archive)
		with tarfile.open(archive) as tar:
			tar.extractall(sdk, filter='data')
		os.remove(archive)
	return destination


def install():
	"""Installs the WASI packages beside the page scripts, which import them by relative path in the browser and Node alike."""
	if not all(os.path.isdir(os.path.join(out, 'node_modules', *package.rpartition('@')[0].split('/'))) for package in packages):
		subprocess.run(['npm', 'install', '--no-save', '--no-package-lock', '--prefix', out, *packages],
			check=True, shell=os.name == 'nt')


def build():
	"""Builds the wasm test binary into bin/wasi and copies the page scripts beside it."""
	sysroot = os.environ.get('WASI_SYSROOT') or fetch(f'wasi-sysroot-{sdk_version}.0')
	builtins = os.environ.get('WASI_BUILTINS') or os.path.join(
		fetch(f'libclang_rt-{sdk_version}.0'), 'wasm32-unknown-wasip1-threads', 'libclang_rt.builtins.a')
	library_directory = os.path.join(sysroot, 'lib', target)

	sources = sorted(os.path.relpath(path, root) for path in glob.glob(os.path.join(root, 'source', 'fp', '**', '*.d'), recursive=True))
	os.makedirs(out, exist_ok=True)
	compile_command = [compiler, '-mtriple=wasm32-unknown-wasi', '-mattr=+atomics,+bulk-memory', '-betterC', '-checkaction=C', '-unittest',
		'-Isource', '-Itests', '-od=' + out, *sources, os.path.join('tests', 'runner.d')]
	# The long-double archive replaces libc's printf, so it must come first; D's `real` is a 128-bit long double here.
	# @emnapi/wasi-threads calls the exported malloc and free to pass each spawned thread its id.
	link_arguments = [os.path.join(library_directory, 'crt1-command.o'), '-L' + library_directory, '-lc-printscan-long-double', '-lc', builtins,
		'--import-memory', '--export-memory', '--shared-memory', f'--max-memory={maximum_memory}',
		'--export=malloc', '--export=free']

	linker = os.environ.get('WASM_LD') or shutil.which('wasm-ld')
	if linker:
		object_file = os.path.join(out, 'libfp-tests.o')
		subprocess.run([*compile_command, '-c', '-of=' + object_file], cwd=root, check=True)
		subprocess.run([linker, '-o', wasm, *link_arguments, object_file], cwd=root, check=True)
	else:
		subprocess.run([*compile_command, '--link-internally', '-of=' + wasm, *('-L' + argument for argument in link_arguments)], cwd=root, check=True)

	for name in os.listdir(page):
		shutil.copy(os.path.join(page, name), out)
	install()


class IsolatedHandler(http.server.SimpleHTTPRequestHandler):
	"""Serves with the headers that make a page cross-origin isolated, without which a browser offers no shared memory."""
	def end_headers(self):
		"""Adds the cross-origin isolation headers, then ends the header block."""
		self.send_header('Cross-Origin-Opener-Policy', 'same-origin')
		self.send_header('Cross-Origin-Embedder-Policy', 'require-corp')
		super().end_headers()


def serve(port):
	"""Serves bin/wasi on `port` until interrupted."""
	handler = functools.partial(IsolatedHandler, directory=out)
	with http.server.ThreadingHTTPServer(('localhost', port), handler) as server:
		print(f'open http://localhost:{port}/ to run the tests (Ctrl+C stops the server)', file=sys.stderr)
		try:
			server.serve_forever()
		except KeyboardInterrupt:
			pass


def run_node():
	"""Runs the page script under Node and returns the tests' exit status."""
	return subprocess.run(['node', os.path.join(out, 'node.mjs'), wasm]).returncode


def main():
	"""Parses the command line, builds, then serves or runs the tests as asked."""
	parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
	mode = parser.add_mutually_exclusive_group()
	mode.add_argument('--serve', nargs='?', const=8000, type=int, metavar='PORT', help='serve the test page for a browser')
	mode.add_argument('--node', action='store_true', help='run the tests under Node')
	options = parser.parse_args()

	build()
	if options.serve:
		serve(options.serve)
	elif options.node:
		sys.exit(run_node())


if __name__ == '__main__':
	main()
