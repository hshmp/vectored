import 'dart:typed_data';

void pickBrowserFile(
  String accept,
  void Function(String name, Uint8List bytes) onLoaded, {
  void Function(String error)? onError,
}) {}

void Function() attachFileDropZone(
  String elementId, {
  required void Function(bool dragging) onDragChange,
  required void Function(String name, Uint8List bytes) onFileDropped,
  void Function(String error)? onError,
}) {
  return () {};
}

void downloadBrowserFile(String filename, Uint8List bytes, String mimeType) {}
