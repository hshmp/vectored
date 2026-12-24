@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// The two lines every library file starts with.
const _header = [
  '// Copyright 2026 hshmp. Licensed under the GNU AGPL v3, or commercially.',
  '// SPDX-License-Identifier: AGPL-3.0-only',
];

void main() {
  test('every library file starts with the license header', () {
    final files = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'))
        .toList();
    expect(files, isNotEmpty);
    final missing = [
      for (final file in files)
        if (!_startsWithHeader(file.readAsLinesSync())) file.path,
    ];
    expect(missing, isEmpty,
        reason: 'These files need the two license lines at the top:\n'
            '${_header.join('\n')}');
  });
}

bool _startsWithHeader(List<String> lines) =>
    lines.length >= _header.length &&
    lines[0].trimRight() == _header[0] &&
    lines[1].trimRight() == _header[1];
