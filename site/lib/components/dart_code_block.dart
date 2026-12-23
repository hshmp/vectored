import 'dart:async';

import 'package:jaspr/jaspr.dart';

import 'clipboard.dart';
import 'md_button.dart';

const _dartKeywords = {
  'abstract',
  'as',
  'assert',
  'async',
  'await',
  'base',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'default',
  'deferred',
  'do',
  'else',
  'enum',
  'export',
  'extends',
  'extension',
  'external',
  'factory',
  'false',
  'final',
  'finally',
  'for',
  'get',
  'if',
  'implements',
  'import',
  'in',
  'interface',
  'is',
  'late',
  'library',
  'mixin',
  'new',
  'null',
  'on',
  'operator',
  'part',
  'required',
  'rethrow',
  'return',
  'sealed',
  'set',
  'show',
  'static',
  'super',
  'switch',
  'sync',
  'this',
  'throw',
  'true',
  'try',
  'typedef',
  'var',
  'void',
  'when',
  'while',
  'with',
  'yield',
};

const _builtinTypes = {
  'bool',
  'double',
  'dynamic',
  'int',
  'num',
  'Never',
  'Object',
  'String',
};

class _Token {
  final String text;
  final String? kind;

  const _Token(this.text, [this.kind]);
}

/// Lightweight Dart lexer for zero-dependency syntax highlighting.
List<_Token> _tokenizeDart(String source) {
  final tokens = <_Token>[];
  final n = source.length;
  var i = 0;

  bool isIdentStart(int c) =>
      (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36;
  bool isIdentPart(int c) => isIdentStart(c) || (c >= 48 && c <= 57);
  bool isDigit(int c) => c >= 48 && c <= 57;

  while (i < n) {
    final c = source.codeUnitAt(i);

    // Line comment
    if (c == 47 && i + 1 < n && source.codeUnitAt(i + 1) == 47) {
      final start = i;
      while (i < n && source.codeUnitAt(i) != 10) {
        i++;
      }
      tokens.add(_Token(source.substring(start, i), 'tok-comment'));
      continue;
    }

    // Block comment
    if (c == 47 && i + 1 < n && source.codeUnitAt(i + 1) == 42) {
      final start = i;
      i += 2;
      while (i + 1 < n &&
          !(source.codeUnitAt(i) == 42 && source.codeUnitAt(i + 1) == 47)) {
        i++;
      }
      if (i + 1 < n) i += 2;
      tokens.add(_Token(source.substring(start, i), 'tok-comment'));
      continue;
    }

    // Single or double quoted string
    if (c == 39 || c == 34) {
      final quote = c;
      final start = i;
      i++;
      while (i < n) {
        final ch = source.codeUnitAt(i);
        if (ch == 92 && i + 1 < n) {
          i += 2;
          continue;
        }
        i++;
        if (ch == quote) break;
      }
      tokens.add(_Token(source.substring(start, i), 'tok-string'));
      continue;
    }

    // Number literal
    if (isDigit(c)) {
      final start = i;
      while (i < n &&
          (isDigit(source.codeUnitAt(i)) ||
              source.codeUnitAt(i) == 46 ||
              source.codeUnitAt(i) == 120 ||
              source.codeUnitAt(i) == 95)) {
        i++;
      }
      tokens.add(_Token(source.substring(start, i), 'tok-number'));
      continue;
    }

    // Annotation (@override, @pragma)
    if (c == 64 && i + 1 < n && isIdentStart(source.codeUnitAt(i + 1))) {
      final start = i;
      i++;
      while (i < n && isIdentPart(source.codeUnitAt(i))) {
        i++;
      }
      tokens.add(_Token(source.substring(start, i), 'tok-annotation'));
      continue;
    }

    // Identifier / keyword / type / function call
    if (isIdentStart(c)) {
      final start = i;
      while (i < n && isIdentPart(source.codeUnitAt(i))) {
        i++;
      }
      final word = source.substring(start, i);
      final nextIsCall = i < n && source.codeUnitAt(i) == 40;
      String? kind;
      if (_dartKeywords.contains(word)) {
        kind = 'tok-keyword';
      } else if (_builtinTypes.contains(word) ||
          (word.isNotEmpty &&
              word.codeUnitAt(0) >= 65 &&
              word.codeUnitAt(0) <= 90)) {
        kind = 'tok-type';
      } else if (nextIsCall) {
        kind = 'tok-fn';
      }
      tokens.add(_Token(word, kind));
      continue;
    }

    // Punctuation / operator
    if ('(){}[],.;:+-*/%&|<>=!?~'.contains(source[i])) {
      final start = i;
      i++;
      while (i < n && '+-*/%&|<>=!?~'.contains(source[i]) && '+-*/%&|<>=!?~'.contains(source[start])) {
        i++;
      }
      tokens.add(_Token(source.substring(start, i), 'tok-punct'));
      continue;
    }

    // Whitespace / plain text
    final start = i;
    i++;
    while (i < n &&
        !isIdentStart(source.codeUnitAt(i)) &&
        !isDigit(source.codeUnitAt(i)) &&
        source.codeUnitAt(i) != 39 &&
        source.codeUnitAt(i) != 34 &&
        source.codeUnitAt(i) != 47 &&
        source.codeUnitAt(i) != 64 &&
        !'(){}[],.;:+-*/%&|<>=!?~'.contains(source[i])) {
      i++;
    }
    tokens.add(_Token(source.substring(start, i)));
  }

  return tokens;
}

/// Syntax-highlighted Dart code card with a copy button.
class DartCodeBlock extends StatefulComponent {
  final String title;
  final String? filename;
  final String source;

  const DartCodeBlock({
    required this.title,
    required this.source,
    this.filename,
    super.key,
  });

  @override
  State<DartCodeBlock> createState() => _DartCodeBlockState();
}

class _DartCodeBlockState extends State<DartCodeBlock> {
  bool _copied = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _copy() {
    copyTextToClipboard(component.source);
    _timer?.cancel();
    setState(() => _copied = true);
    _timer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final tokens = _tokenizeDart(component.source);

    yield div(classes: 'md-card md-card--elevated hero__code-card', [
      div(classes: 'code-card__header', [
        span(classes: 'code-card__title', [text(component.title)]),
        div(classes: 'code-card__meta', [
          if (component.filename != null)
            span(classes: 'md-code code-card__file', [text(component.filename!)]),
          MdButton(
            icon: _copied ? 'check' : 'content_copy',
            variant: MdButtonVariant.icon,
            dense: true,
            tooltip: _copied ? 'Copied' : 'Copy snippet',
            onPressed: _copy,
          ),
        ]),
      ]),
      pre(classes: 'code-card__pre', [
        code([
          for (final tok in tokens)
            if (tok.kind == null)
              text(tok.text)
            else
              span(classes: tok.kind, [text(tok.text)]),
        ]),
      ]),
    ]);
  }
}
