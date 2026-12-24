import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

const _maxBrowserFileBytes = 64 * 1024 * 1024; // 64 MB

Future<void> _readFile(
  web.File file,
  void Function(String name, Uint8List bytes) onLoaded,
  void Function(String error)? onError,
) async {
  try {
    if (file.size == 0) {
      onError?.call('"${file.name}" is empty (0 bytes).');
      return;
    }
    if (file.size > _maxBrowserFileBytes) {
      final mb = (file.size / (1024 * 1024)).toStringAsFixed(1);
      onError?.call(
        '"${file.name}" is $mb MB. The browser WebAssembly studio supports files up to 64 MB.',
      );
      return;
    }
    final jsBuf = await file.arrayBuffer().toDart;
    final bytes = jsBuf.toDart.asUint8List();
    onLoaded(file.name, bytes);
  } catch (e) {
    onError?.call('Could not read "${file.name}": $e');
  }
}

void pickBrowserFile(
  String accept,
  void Function(String name, Uint8List bytes) onLoaded, {
  void Function(String error)? onError,
}) {
  final input = web.document.createElement('input') as web.HTMLInputElement;
  input.type = 'file';
  input.accept = accept;
  input.style.display = 'none';

  late JSFunction onChange;
  late JSFunction onCancel;

  void cleanup() {
    input.removeEventListener('change', onChange);
    input.removeEventListener('cancel', onCancel);
    input.remove();
  }

  onChange = ((web.Event _) {
    final files = input.files;
    if (files != null && files.length > 0) {
      final file = files.item(0);
      if (file != null) {
        _readFile(file, onLoaded, onError);
      }
    }
    cleanup();
  }).toJS;

  onCancel = ((web.Event _) => cleanup()).toJS;

  input.addEventListener('change', onChange);
  input.addEventListener('cancel', onCancel);
  web.document.body?.append(input);
  input.click();
}

void Function() attachFileDropZone(
  String elementId, {
  required void Function(bool dragging) onDragChange,
  required void Function(String name, Uint8List bytes) onFileDropped,
  void Function(String error)? onError,
}) {
  final el = web.document.getElementById(elementId);
  if (el == null) return () {};

  var dragDepth = 0;

  final onDragEnter = ((web.Event raw) {
    raw.preventDefault();
    dragDepth++;
    if (dragDepth == 1) onDragChange(true);
  }).toJS;

  final onDragOver = ((web.Event raw) {
    raw.preventDefault();
  }).toJS;

  final onDragLeave = ((web.Event raw) {
    raw.preventDefault();
    dragDepth--;
    if (dragDepth <= 0) {
      dragDepth = 0;
      onDragChange(false);
    }
  }).toJS;

  final onDrop = ((web.Event raw) {
    raw.preventDefault();
    dragDepth = 0;
    onDragChange(false);
    final dropEvent = raw as web.DragEvent;
    final files = dropEvent.dataTransfer?.files;
    if (files == null || files.length == 0) {
      onError?.call('Drop a single tabular file (Parquet, Arrow, .vctr, CSV, TSV, or JSON).');
      return;
    }
    final file = files.item(0);
    if (file != null) {
      _readFile(file, onFileDropped, onError);
    }
  }).toJS;

  el.addEventListener('dragenter', onDragEnter);
  el.addEventListener('dragover', onDragOver);
  el.addEventListener('dragleave', onDragLeave);
  el.addEventListener('drop', onDrop);

  return () {
    el.removeEventListener('dragenter', onDragEnter);
    el.removeEventListener('dragover', onDragOver);
    el.removeEventListener('dragleave', onDragLeave);
    el.removeEventListener('drop', onDrop);
  };
}

void downloadBrowserFile(String filename, Uint8List bytes, String mimeType) {
  final blob = web.Blob(
    [bytes.toJS].toJS,
    web.BlobPropertyBag(type: mimeType),
  );
  final url = web.URL.createObjectURL(blob);
  final anchor = web.document.createElement('a') as web.HTMLAnchorElement;
  anchor.href = url;
  anchor.download = filename;
  anchor.style.display = 'none';
  web.document.body?.append(anchor);
  anchor.click();
  anchor.remove();
  Timer(const Duration(seconds: 2), () {
    web.URL.revokeObjectURL(url);
  });
}
