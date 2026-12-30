import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import 'pipe_transport.dart';

const kTunnelPipe = r'\\.\pipe\Anoya.tunnel';

// Without FILE_FLAG_OVERLAPPED, WriteFile waits behind the pending ReadFile and deadlocks.
class WinPipeLink implements PipeLink {
  WinPipeLink([this.path = kTunnelPipe]);

  final String path;
  HANDLE? _handle;
  final _incoming = StreamController<List<int>>();
  HANDLE? _closing;

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  @override
  Future<void> connect() async {
    final name = path.toNativeUtf16();
    final HANDLE handle;
    try {
      final opened = CreateFile(
        PCWSTR(name),
        GENERIC_READ | GENERIC_WRITE,
        FILE_SHARE_NONE,
        null,
        OPEN_EXISTING,
        FILE_FLAG_OVERLAPPED,
        null,
      );
      if (!opened.value.isValid) {
        throw StateError('cannot open $path: error ${opened.error}');
      }
      handle = opened.value;
    } finally {
      calloc.free(name);
    }
    final closing = CreateEvent(null, true, false, null).value;
    if (!closing.isValid) {
      CloseHandle(handle);
      throw StateError('cannot create pipe shutdown event');
    }
    final port = ReceivePort();
    try {
      await Isolate.spawn(_readLoop, (
        handle.address,
        closing.address,
        port.sendPort,
      ));
    } catch (_) {
      CloseHandle(handle);
      CloseHandle(closing);
      port.close();
      rethrow;
    }
    _handle = handle;
    _closing = closing;
    port.listen((msg) {
      if (msg == null) {
        port.close();
        _handle = null;
        _closing = null;
        CloseHandle(handle);
        CloseHandle(closing);
        _incoming.close();
      } else {
        _incoming.add(msg as Uint8List);
      }
    });
  }

  static int _transfer(
    HANDLE handle,
    Win32Result<bool> Function(Pointer<OVERLAPPED> overlapped) start, {
    HANDLE? closing,
  }) {
    final overlapped = calloc<OVERLAPPED>();
    final count = calloc<Uint32>();
    final event = CreateEvent(null, true, false, null).value;
    try {
      if (!event.isValid) return -1;
      overlapped.ref.hEvent = event;
      final result = start(overlapped);
      if (!result.value && result.error != ERROR_IO_PENDING) return -1;
      if (!result.value && closing != null) {
        while (WaitForSingleObject(event, 100).value == WAIT_TIMEOUT) {
          if (WaitForSingleObject(closing, 0).value == WAIT_TIMEOUT) continue;
          CancelIoEx(handle, overlapped);
          break;
        }
      }
      // Cancellation is asynchronous. Keep the buffer and OVERLAPPED alive until completion.
      if (!GetOverlappedResult(handle, overlapped, count, true).value) {
        return -1;
      }
      return count.value;
    } finally {
      if (event.isValid) CloseHandle(event);
      calloc.free(count);
      calloc.free(overlapped);
    }
  }

  static void _readLoop((int, int, SendPort) args) {
    final (address, closeAddress, port) = args;
    final closing = HANDLE(Pointer.fromAddress(closeAddress));
    final handle = HANDLE(Pointer.fromAddress(address));
    const size = 64 * 1024;
    final buf = calloc<Uint8>(size);
    try {
      while (WaitForSingleObject(closing, 0).value == WAIT_TIMEOUT) {
        final read = _transfer(
          handle,
          (o) => ReadFile(handle, buf, size, null, o),
          closing: closing,
        );
        if (read <= 0) break;
        port.send(Uint8List.fromList(buf.asTypedList(read)));
      }
    } finally {
      calloc.free(buf);
      port.send(null);
    }
  }

  @override
  void write(List<int> bytes) {
    final handle = _handle;
    if (handle == null) return;
    final buf = calloc<Uint8>(bytes.length);
    try {
      buf.asTypedList(bytes.length).setAll(0, bytes);
      var offset = 0;
      while (offset < bytes.length) {
        final written = _transfer(
          handle,
          (o) =>
              WriteFile(handle, buf + offset, bytes.length - offset, null, o),
        );
        if (written <= 0) {
          close();
          break;
        }
        offset += written;
      }
    } finally {
      calloc.free(buf);
    }
  }

  @override
  void close() {
    _handle = null;
    final closing = _closing;
    if (closing != null) SetEvent(closing);
  }
}
