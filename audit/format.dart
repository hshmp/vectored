// Checks plain `//` comments against STYLE.md, and fixes what is safe.
//
//   dart run audit/format.dart        # report only
//   dart run audit/format.dart --fix  # also rewrite files
//
// Only the package's own folders are read; site/, vendored code and tool
// folders are left alone. `///` doc comments, license headers and anything
// inside strings are never touched. The one fix: decorative dividers go.
// Spacing is kept, as comments may line up tables. Leading capitals that
// are not code, and comments that read as sentences, are warnings.
import 'dart:io';

const String _green = '\x1B[32m';
const String _yellow = '\x1B[33m';
const String _reset = '\x1B[0m';

/// The folders read, from the package root.
const _roots = ['lib', 'test', 'benchmarks', 'example', 'audit'];

/// Folder names never entered.
const _ignored = {
  '.git',
  '.dart_tool',
  'build',
  '.idea',
  '.vscode',
  'matrix2d_compat',
};

void main(List<String> args) async {
  final fix = args.contains('--fix');
  final files = _findDartFiles(Directory.current);
  final touched = <String>[];
  final warnings = <String>[];

  for (final file in files) {
    final original = await file.readAsString();
    final updated = formatSource(original, _relativePath(file.path), warnings);
    if (updated == original) continue;
    touched.add(_relativePath(file.path));
    if (fix) await file.writeAsString(updated);
  }

  if (warnings.isNotEmpty) {
    stdout.writeln('${_yellow}warnings$_reset');
    for (final warning in warnings) {
      stdout.writeln('$_yellow- $warning$_reset');
    }
    stdout.writeln('');
  }
  for (final path in touched) {
    stdout.writeln('${fix ? 'fixed' : 'would fix'} $path');
  }
  final count = touched.length == 1 ? '1 file' : '${touched.length} files';
  stdout.writeln(fix
      ? '$_green$count fixed$_reset'
      : '$_green$count to fix; run with --fix to write$_reset');
}

List<File> _findDartFiles(Directory root) {
  final candidates = <File>[];
  final stack = [
    for (final name in _roots) Directory('${root.path}/$name'),
  ];
  while (stack.isNotEmpty) {
    final current = stack.removeLast();
    if (!current.existsSync()) continue;
    for (final entity in current.listSync(followLinks: false)) {
      final name = entity.path.split(RegExp(r'[\\/]')).last;
      if (entity is Directory) {
        if (!_ignored.contains(name)) stack.add(entity);
      } else if (entity is File && name.endsWith('.dart')) {
        candidates.add(entity);
      }
    }
  }
  candidates.sort((a, b) => a.path.compareTo(b.path));
  return candidates;
}

/// Returns [source] with its plain comments fixed, adding to [warnings]
/// what needs a person.
String formatSource(String source, String path, List<String> warnings) {
  final crlf = source.contains('\r\n');
  final lines = source.replaceAll('\r\n', '\n').split('\n');
  final scanner = _Scanner();
  final code = _codeWords(source);
  final output = <String>[];
  for (var index = 0; index < lines.length; index++) {
    final line = lines[index];
    final at = scanner.commentStart(line);
    if (at == null) {
      output.add(line);
      continue;
    }
    final fixed = _fixComment(line, at, code, '$path:${index + 1}', warnings);
    if (fixed != null) output.add(fixed);
  }
  final result = output.join('\n');
  return crlf ? result.replaceAll('\n', '\r\n') : result;
}

/// Fixes the plain comment starting at [at] in [line]; null drops the line.
String? _fixComment(String line, int at, Set<String> code, String where,
    List<String> warnings) {
  final rest = line.substring(at);
  if (rest.startsWith('///')) return line; // doc comments: sentences allowed
  final body = rest.substring(2).trim();
  if (body.isEmpty) return line;
  if (RegExp(r'^(Copyright|SPDX-License-Identifier)\b').hasMatch(body)) {
    return line;
  }
  final before = line.substring(0, at);
  final wholeLine = before.trim().isEmpty;

  if (RegExp(r'^[-=_#*~]{3,}$').hasMatch(body)) {
    warnings.add('$where: decorative divider');
    return wholeLine ? null : before.trimRight();
  }

  // names such as Dart keep their capital, so a capital is only flagged
  final first = RegExp(r'^([A-Z][a-z]+)\b').firstMatch(body)?.group(1);
  if (first != null && !code.contains(first)) {
    warnings.add('$where: starts with "$first"; lower it unless a name');
  }
  if (RegExp(r'[a-z][.!]$').hasMatch(body) &&
      !RegExp(r'\b(e\.g|i\.e|etc)\.$').hasMatch(body)) {
    warnings.add('$where: comment reads as a sentence; STYLE.md wants notes');
  }
  return line;
}

/// Words used as identifiers in [source] outside comments and strings, so
/// a comment starting with one keeps its capital.
Set<String> _codeWords(String source) {
  final words = <String>{};
  final scanner = _Scanner();
  for (final line in source.replaceAll('\r\n', '\n').split('\n')) {
    final at = scanner.commentStart(line);
    final code = at == null ? line : line.substring(0, at);
    words.addAll(RegExp(r'[A-Za-z_]\w*').allMatches(code).map((m) => m[0]!));
  }
  return words;
}

/// Finds where a line's comment starts, skipping strings, including
/// triple-quoted strings that span lines.
final class _Scanner {
  String? _open; // the quote of a string still open from earlier lines
  bool _raw = false;

  /// Where a `//` comment starts in [line], or null when there is none.
  int? commentStart(String line) {
    var i = 0;
    while (i < line.length) {
      final open = _open;
      if (open != null) {
        if (!_raw && line[i] == r'\') {
          i += 2;
          continue;
        }
        if (line.startsWith(open, i)) {
          _open = null;
          i += open.length;
          continue;
        }
        i++;
        continue;
      }
      if (line.startsWith('//', i)) return i;
      if (line.startsWith('/*', i)) return null; // block comments: left alone
      final char = line[i];
      if (char == "'" || char == '"') {
        _raw = i > 0 && line[i - 1] == 'r';
        final triple = char * 3;
        _open = line.startsWith(triple, i) ? triple : char;
        i += _open!.length;
        continue;
      }
      i++;
    }
    // a one-line string never runs past its line
    if (_open != null && _open!.length == 1) _open = null;
    return null;
  }
}

String _relativePath(String path) {
  final root = Directory.current.path;
  return path.startsWith(root) ? path.substring(root.length + 1) : path;
}
