#!/usr/bin/env python3
"""Checks libfp's DDoc against AGENTS.md: every `---` example compiles and passes under -betterC, and every public definition is documented, with an example if it is a function.

Each example becomes a unittest in a generated module that imports only the module it documents, as a user would: outside package `fp`, unless it documents a `package` definition.
`#line` directives point failures back at the example's line in the source.

Usage: tools/doctest.py    (set DC to use a compiler other than ldc2)
"""
import glob, os, re, subprocess, sys

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
out = os.path.join(root, 'bin', 'doctest')
compiler = os.environ.get('DC', 'ldc2')
executable = os.path.join(out, 'doctests' + ('.exe' if os.name == 'nt' else ''))


def ddoc_blocks(lines):
	"""Yields (end, body) for each DDoc comment: the index of the line after it, and its (line number, text) pairs."""
	index = 0
	while index < len(lines):
		stripped = lines[index].strip()
		if stripped.startswith('///'):
			body = []
			while index < len(lines) and lines[index].strip().startswith('///'):
				text = lines[index].strip()[3:]
				body.append((index + 1, text[1:] if text.startswith(' ') else text))
				index += 1
			yield index, body
		elif stripped.startswith('/**') and not stripped.startswith('/**/'):
			body = []
			first = stripped[3:]
			if first.endswith('*/'):
				yield index + 1, [(index + 1, first[:-2].strip())]
				index += 1
				continue
			if first.strip():
				body.append((index + 1, first.strip()))
			index += 1
			while index < len(lines) and '*/' not in lines[index]:
				body.append((index + 1, re.sub(r'^\s*\*\s?', '', lines[index])))
				index += 1
			yield index + 1, body
			index += 1
		else:
			index += 1


def is_function(declaration):
	"""Whether the declaration `declaration` starts a function or function template, which must have an example."""
	if declaration.startswith(('struct', 'enum', 'alias', 'module', 'package struct', 'package enum')):
		return declaration.startswith('struct') and '(' in declaration.split('{')[0]
	if '=' in declaration.split('(')[0]:
		return False
	return declaration.startswith(('mixin template', 'pragma(inline')) or bool(
		re.match(r'(package\s+|extern\s*\(C\)\s*)?[\w!().\[\]* ]+?\s+\w+(\([^)]*\))?\(', declaration))


def check(path, lines, problems, examples):
	"""Appends to `problems` each definition in `lines` missing documentation, or an example if it is a function, and to `examples` each `---` example as (first line, code lines, whether it documents a `package` definition)."""
	documented = set()
	for end, body in ddoc_blocks(lines):
		declared_at = end
		while declared_at < len(lines) and not lines[declared_at].strip():
			declared_at += 1
		documented.add(declared_at)
		declaration = lines[declared_at].strip() if declared_at < len(lines) else ''
		after_pragmas = declared_at
		while after_pragmas < len(lines) and lines[after_pragmas].strip().startswith('pragma('):
			after_pragmas += 1
		package = after_pragmas < len(lines) and lines[after_pragmas].strip().startswith('package')
		found = []
		code = None
		for line, text in body:
			if text.strip() == '---':
				if code is None:
					code = (line + 1, [], package)
				else:
					found.append(code)
					code = None
			elif code is not None:
				code[1].append(text)
		ditto = any(text.strip().lower().startswith('ditto') for _, text in body)
		if is_function(declaration) and not package and not found and not ditto:
			problems.append(f'{path}:{declared_at + 1}: documented without an example: {declaration}')
		examples += found

	# A top-level declaration with no DDoc directly above it (past any pragma); `private` ones, and helpers and tests sections, are skipped.
	skip = ('//', '/*', '*', 'import', 'static import', 'public import', 'module', 'unittest', '}', '@nogc', 'version',
		'else', '{', '~', '"', ')', ';', 'pragma(inline', 'shared static', 'private')
	depth = 0
	in_helpers = False
	for index, line in enumerate(lines):
		stripped = line.strip()
		if stripped.startswith('// ---'):
			in_helpers = stripped.startswith(('// --- helpers', '// --- private helpers', '// --- tests'))
		if not in_helpers and depth == 0 and stripped and not stripped.startswith(skip) and re.match(r'[\w(]', stripped) and index not in documented:
			previous = index - 1
			while previous >= 0 and lines[previous].strip().startswith('pragma('):
				previous -= 1
			above = lines[previous].strip() if previous >= 0 else ''
			if not (above.startswith('///') or above.endswith('*/')):
				problems.append(f'{path}:{index + 1}: undocumented: {stripped}')
		depth += line.count('{') - line.count('}')


def modules_in(sources):
	"""Returns the module name each file in `sources` declares."""
	return [re.search(r'^module\s+([\w.]+);', open(path, encoding='utf-8').read(), re.M).group(1) for path in sources]


def add_readme_examples(generated, reachable):
	"""Extracts fenced ```d blocks from README.md into generated test modules (running main() blocks and compiling module blocks)."""
	readme = os.path.join(root, 'README.md')
	if not os.path.isfile(readme):
		return
	text = open(readme, encoding='utf-8').read()
	main_re = re.compile(r'\bextern\s*\(\s*C\s*\)\s+int\s+main\s*\(\s*\)')
	module_re = re.compile(r'^\s*module\s+([\w.]+)\s*;', re.M)
	for block, match in enumerate(re.finditer(r'^```d\b[^\n]*\n(.*?)^```', text, re.M | re.S)):
		line = text[:match.start()].count('\n') + 2
		code = match.group(1)
		if module_re.search(code):
			lines = code.splitlines()
			module_line = next(index for index, text in enumerate(lines) if module_re.match(text))
			lines.insert(module_line + 1, f'#line {line + module_line + 1} "README.md"')
			open(os.path.join(out, f'doctest_readme_{block}.d'), 'w', encoding='utf-8').write('\n'.join(lines) + '\n')
		elif main_re.search(code):
			name = f'doctest_readme_{block}'
			generated.append(name)
			rewritten = main_re.sub('int doctest_readme_main()', code, count=1)
			body = [f'module {name};', f'#line {line} "README.md"', rewritten.rstrip(),
				f'#line {200000 + 1000 * block} "doctest"', 'unittest {', '\tassert(doctest_readme_main() == 0);', '}']
			open(os.path.join(out, name + '.d'), 'w', encoding='utf-8').write('\n'.join(body) + '\n')
		else:
			name = f'doctest_readme_{block}'
			generated.append(name)
			body = [f'module {name};'] + [f'static import {other};' for other in reachable]
			body += [f'#line {200000 + 1000 * block} "doctest"', 'unittest {', f'#line {line} "README.md"', code.rstrip(), '}']
			open(os.path.join(out, name + '.d'), 'w', encoding='utf-8').write('\n'.join(body) + '\n')


def main():
	"""Generates a unittest module per documented module, builds them with the sources under -betterC and runs them, then reports the documentation problems; returns the exit status."""
	os.makedirs(out, exist_ok=True)
	for old in glob.glob(os.path.join(out, '*.d')):
		os.remove(old)

	sources = sorted(glob.glob(os.path.join(root, 'source', 'fp', '**', '*.d'), recursive=True))
	modules = []
	problems = []
	generated = []
	for path in sources:
		text = open(path, encoding='utf-8').read()
		module = re.search(r'^module\s+([\w.]+);', text, re.M).group(1)
		modules.append(module)
		relative = os.path.relpath(path, root).replace(os.sep, '/')
		examples = []
		check(relative, text.split('\n'), problems, examples)
		for package, prefix in ((False, 'doctest_'), (True, 'fp.doctest_')):
			chosen = [(line, code) for line, code, inside in examples if inside == package]
			if not chosen:
				continue
			name = prefix + module.replace('.', '_')
			generated.append(name)
			body = [f'module {name};', f'import {module};']
			body += [f'static import {other};' for other in modules_in(sources) if other not in (module, 'fp')]
			for number, (line, code) in enumerate(chosen):
				# A distinct line per unittest keeps their generated names apart.
				body.append(f'#line {100000 + 1000 * number} "doctest"')
				body.append('unittest {')
				body.append(f'#line {line} "{relative}"')
				body += code
				body.append('}')
			open(os.path.join(out, name.replace('.', '_') + '.d'), 'w', encoding='utf-8').write('\n'.join(body) + '\n')

	add_readme_examples(generated, [other for other in modules_in(sources) if other != 'fp'])
	runner = ['module doctest_runner;', 'import core.stdc.stdio : printf;']
	runner += [f'static import {name};' for name in generated]
	runner += ['extern(C) int main() {', '\tint total = 0;']
	runner += [f'\tforeach (test; __traits(getUnitTests, {name})) {{ test(); ++total; }}' for name in generated]
	runner += ['\tprintf("doctest: all %d examples passed.\\n", total);', '\treturn 0;', '}']
	open(os.path.join(out, 'doctest_runner.d'), 'w', encoding='utf-8').write('\n'.join(runner) + '\n')

	for problem in problems:
		print(problem)

	command = [compiler, '-betterC', '-checkaction=C', '-unittest', '-I' + os.path.join(root, 'source'), '-I' + out,
		'-of=' + executable] + sources + sorted(glob.glob(os.path.join(out, '*.d')))
	if subprocess.run(command, cwd=root).returncode != 0:
		return 1
	if subprocess.run([executable], cwd=root).returncode != 0:
		return 1
	if problems:
		print(f'doctest: {len(problems)} documentation problems')
		return 1
	return 0


if __name__ == '__main__':
	sys.exit(main())
