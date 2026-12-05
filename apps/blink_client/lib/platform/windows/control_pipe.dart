import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

import 'package:blink_client/platform/control_protocol.dart';
import 'package:blink_client/platform/windows/win32_bindings.dart';

/// Outcome status of a control-pipe client request.
enum ControlClientStatus { ok, busy, noServer, error }

/// Result returned by [ControlPipeClient].
class ControlClientResult {
  const ControlClientResult({required this.status, this.response, this.detail});

  final ControlClientStatus status;
  final ControlResponse? response;
  final String? detail;

  /// Exit code contract shared with `scripts/package.py`:
  /// - `0`: accepted (`{"ok": true}`) or no running instance
  /// - `2`: running instance replied `busy`
  /// - `1`: pipe/protocol error
  int get exitCodeForQuitForUpdate {
    switch (status) {
      case ControlClientStatus.ok:
      case ControlClientStatus.noServer:
        return 0;
      case ControlClientStatus.busy:
        return 2;
      case ControlClientStatus.error:
        return 1;
    }
  }

  int get exitCodeForFocus => status == ControlClientStatus.ok ? 0 : 1;
}

/// Win32 named pipe client for `\\.\pipe\<identity>-control`.
class ControlPipeClient {
  ControlPipeClient._();

  /// Sends a single structured [command] line to [pipeName] and parses the
  /// JSON reply.
  static Future<ControlClientResult> sendCommand(
    String pipeName,
    ControlCommand command, {
    bool retryOnNotFound = false,
    Duration connectTimeout = const Duration(seconds: 5),
    Duration readTimeout = const Duration(seconds: 65),
    bool grantForegroundToServer = false,
  }) async {
    final payload = utf8.encode(
      ControlRequest.fromCommand(command).encodeLine(),
    );
    return sendRawBytes(
      pipeName,
      payload,
      retryOnNotFound: retryOnNotFound,
      connectTimeout: connectTimeout,
      readTimeout: readTimeout,
      grantForegroundToServer: grantForegroundToServer,
    );
  }

  /// Sends raw request bytes to [pipeName] and decodes the response line.
  ///
  /// Exposed for both production client calls and real named-pipe negative
  /// tests (invalid JSON, unknown commands, oversized lines).
  ///
  /// With [grantForegroundToServer], the connected server process is allowed
  /// to take the foreground (`AllowSetForegroundWindow`) before the request is
  /// written, so a `focus` handoff from a user-launched second instance can
  /// actually raise the tray-resident primary window.
  static Future<ControlClientResult> sendRawBytes(
    String pipeName,
    List<int> requestBytes, {
    bool retryOnNotFound = false,
    Duration connectTimeout = const Duration(seconds: 5),
    Duration readTimeout = const Duration(seconds: 65),
    bool grantForegroundToServer = false,
  }) async {
    if (!Platform.isWindows) {
      return const ControlClientResult(
        status: ControlClientStatus.error,
        detail: 'Named pipes are only supported on Windows',
      );
    }

    final connectWatch = Stopwatch()..start();
    final connectTimeoutMs = connectTimeout.inMilliseconds;
    final pipeNamePtr = pipeName.toNativeUtf16();
    HANDLE? pipeHandle;
    HANDLE? ioEvent;
    Pointer<IoStatusBlock> iosb = nullptr;
    Pointer<IoStatusBlock> cancelIosb = nullptr;

    try {
      var clobberedErrorRetries = 0;
      while (true) {
        final created = CreateFile(
          PCWSTR(pipeNamePtr),
          GENERIC_READ | GENERIC_WRITE,
          FILE_SHARE_NONE,
          nullptr,
          OPEN_EXISTING,
          FILE_FLAG_OVERLAPPED,
          null,
        );

        if (created.value.isValid) {
          pipeHandle = created.value;
          break;
        }

        final remainingMs = connectTimeoutMs - connectWatch.elapsedMilliseconds;
        if (created.error == ERROR_SUCCESS) {
          // Dart VM runtime transitions (e.g. TlsGetValue during GC, safepoint,
          // or JIT OSR) can reset thread-local LastError to 0 between the
          // CreateFileW and GetLastError FFI calls. Retry immediately while
          // bounded so we observe the real Win32 error code.
          if (clobberedErrorRetries < 256 &&
              (clobberedErrorRetries < 16 || remainingMs > 0)) {
            clobberedErrorRetries++;
            continue;
          }
          return const ControlClientResult(
            status: ControlClientStatus.error,
            detail: 'Timed out retrying CreateFile after clobbered LastError',
          );
        }
        clobberedErrorRetries = 0;

        if (created.error == ERROR_PIPE_BUSY) {
          if (remainingMs <= 0) {
            return const ControlClientResult(
              status: ControlClientStatus.error,
              detail: 'Timed out waiting for busy control pipe',
            );
          }
          final waited = BlinkWin32.waitNamedPipeW(
            pipeNamePtr,
            remainingMs.clamp(1, 500),
          );
          if (waited == 0 &&
              connectTimeoutMs - connectWatch.elapsedMilliseconds > 0) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          continue;
        }

        if (created.error == ERROR_FILE_NOT_FOUND) {
          if (!retryOnNotFound || remainingMs <= 0) {
            return const ControlClientResult(
              status: ControlClientStatus.noServer,
              detail: 'Control pipe server not running',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
          continue;
        }

        return ControlClientResult(
          status: ControlClientStatus.error,
          detail: 'CreateFile("$pipeName") failed (${created.error})',
        );
      }

      if (grantForegroundToServer) {
        BlinkWin32.allowPipeServerForeground(pipeHandle);
      }

      final eventRes = CreateEvent(nullptr, true, false, null);
      if (!eventRes.value.isValid) {
        return ControlClientResult(
          status: ControlClientStatus.error,
          detail: 'CreateEvent(client io) failed (${eventRes.error})',
        );
      }
      ioEvent = eventRes.value;
      iosb = calloc<IoStatusBlock>();
      cancelIosb = calloc<IoStatusBlock>();

      // Write full request payload via overlapped NtWriteFile (returning
      // NTSTATUS directly, immune to GetLastError clobbering, and never
      // calling FlushFileBuffers so oversized rejections cannot deadlock).
      if (requestBytes.isNotEmpty) {
        final writeWatch = Stopwatch()..start();
        final writeTimeoutMs = connectTimeoutMs < 5000
            ? 5000
            : connectTimeoutMs;
        final writeBuf = calloc<Uint8>(requestBytes.length);
        try {
          writeBuf.asTypedList(requestBytes.length).setAll(0, requestBytes);
          var offset = 0;
          while (offset < requestBytes.length) {
            final remainingMs = writeTimeoutMs - writeWatch.elapsedMilliseconds;
            if (remainingMs <= 0) {
              return const ControlClientResult(
                status: ControlClientStatus.error,
                detail: 'Timed out writing control pipe request',
              );
            }

            _resetNtIo(iosb, ioEvent);
            final remaining = requestBytes.length - offset;
            var status = BlinkWin32.ntWriteFile(
              pipeHandle.cast<Void>(),
              ioEvent.cast<Void>(),
              nullptr,
              nullptr,
              iosb,
              (writeBuf + offset).cast<Void>(),
              remaining,
              nullptr,
              nullptr,
            );
            if (status == kStatusPending) {
              final waitRes = WaitForSingleObject(
                ioEvent,
                remainingMs.clamp(1, writeTimeoutMs),
              );
              if (waitRes.value != WAIT_OBJECT_0) {
                _cancelAndDrainNtIo(pipeHandle, ioEvent, iosb, cancelIosb);
                return const ControlClientResult(
                  status: ControlClientStatus.error,
                  detail: 'Timed out writing control pipe request',
                );
              }
              status = iosb.ref.ntStatus;
            }
            if (status != kStatusSuccess) {
              if (offset > 0 && _isPipeEofStatus(status)) {
                // Server may have rejected an oversized request and already
                // queued its error reply before closing the pipe.
                break;
              }
              return ControlClientResult(
                status: ControlClientStatus.error,
                detail: 'NtWriteFile failed (0x${status.toRadixString(16)})',
              );
            }
            final written = iosb.ref.information;
            if (written <= 0) {
              return const ControlClientResult(
                status: ControlClientStatus.error,
                detail: 'NtWriteFile wrote 0 bytes',
              );
            }
            offset += written;
          }
        } finally {
          calloc.free(writeBuf);
        }
      }

      // Read one line reply via overlapped NtReadFile with bounded timeout.
      final replyBytes = <int>[];
      final readWatch = Stopwatch()..start();
      final readTimeoutMs = readTimeout.inMilliseconds;
      final readBuf = calloc<Uint8>(512);
      try {
        while (replyBytes.length <= kMaxControlLineBytes) {
          final remainingMs = readTimeoutMs - readWatch.elapsedMilliseconds;
          if (remainingMs <= 0) {
            return const ControlClientResult(
              status: ControlClientStatus.error,
              detail: 'Timed out reading control pipe reply',
            );
          }

          _resetNtIo(iosb, ioEvent);
          var status = BlinkWin32.ntReadFile(
            pipeHandle.cast<Void>(),
            ioEvent.cast<Void>(),
            nullptr,
            nullptr,
            iosb,
            readBuf.cast<Void>(),
            512,
            nullptr,
            nullptr,
          );
          if (status == kStatusPending) {
            final waitRes = WaitForSingleObject(
              ioEvent,
              remainingMs.clamp(1, readTimeoutMs),
            );
            if (waitRes.value != WAIT_OBJECT_0) {
              _cancelAndDrainNtIo(pipeHandle, ioEvent, iosb, cancelIosb);
              return const ControlClientResult(
                status: ControlClientStatus.error,
                detail: 'Timed out reading control pipe reply',
              );
            }
            status = iosb.ref.ntStatus;
          }

          if (status == kStatusSuccess) {
            final count = iosb.ref.information;
            if (count <= 0) {
              break;
            }
            final chunk = readBuf.asTypedList(count);
            final nlIndex = chunk.indexOf(0x0A);
            if (nlIndex >= 0) {
              replyBytes.addAll(chunk.sublist(0, nlIndex));
              break;
            }
            replyBytes.addAll(chunk);
          } else if (_isPipeEofStatus(status)) {
            break;
          } else {
            return ControlClientResult(
              status: ControlClientStatus.error,
              detail: 'NtReadFile failed (0x${status.toRadixString(16)})',
            );
          }
        }
      } finally {
        calloc.free(readBuf);
      }

      final line = utf8.decode(replyBytes, allowMalformed: true).trim();
      final response = ControlResponse.tryDecodeLine(line);
      if (response == null) {
        return ControlClientResult(
          status: ControlClientStatus.error,
          detail: 'Malformed control pipe reply: $line',
        );
      }

      if (response.ok) {
        return ControlClientResult(
          status: ControlClientStatus.ok,
          response: response,
        );
      }
      if (response.reason == 'busy') {
        return ControlClientResult(
          status: ControlClientStatus.busy,
          response: response,
        );
      }
      return ControlClientResult(
        status: ControlClientStatus.error,
        response: response,
        detail: response.reason,
      );
    } finally {
      if (pipeHandle != null && pipeHandle.isValid) {
        CloseHandle(pipeHandle);
      }
      if (ioEvent != null && ioEvent.isValid) {
        CloseHandle(ioEvent);
      }
      if (iosb != nullptr) {
        calloc.free(iosb);
      }
      if (cancelIosb != nullptr) {
        calloc.free(cancelIosb);
      }
      calloc.free(pipeNamePtr);
    }
  }
}

typedef ControlCommandHandler = Future<ControlResponse> Function(
  ControlCommand command,
);

/// Single-instance Win32 named pipe server running on a dedicated [Isolate].
///
/// Enforces:
/// - `FILE_FLAG_FIRST_PIPE_INSTANCE` + `nMaxInstances = 1`
/// - `PIPE_REJECT_REMOTE_CLIENTS`
/// - Protected current-user-only DACL (`D:P(A;;GA;;;<currentUserSid>)`)
/// - UI isolate command dispatch with 60s timeout returning `busy`
/// - Clean overlapped-I/O stop via Win32 event handle
class ControlPipeServer {
  ControlPipeServer._({
    required this.pipeName,
    required this._isolate,
    required this._uiReceivePort,
    required this._isolateExited,
    required this._stopEventAddress,
  });

  final String pipeName;
  final Isolate _isolate;
  final ReceivePort _uiReceivePort;
  final Future<void> _isolateExited;
  final int _stopEventAddress;

  bool _stopped = false;

  /// Starts the control pipe server on a background [Isolate].
  static Future<ControlPipeServer> start({
    required String pipeName,
    required ControlCommandHandler onCommand,
    Duration commandTimeout = const Duration(seconds: 60),
    Duration startTimeout = const Duration(seconds: 15),
  }) async {
    if (!Platform.isWindows) {
      throw UnsupportedError('ControlPipeServer is only supported on Windows');
    }

    final uiReceivePort = ReceivePort();
    final exitPort = ReceivePort();
    final exitCompleter = Completer<void>();
    final readyCompleter = Completer<int>();
    exitPort.listen((_) {
      if (!exitCompleter.isCompleted) {
        exitCompleter.complete();
      }
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError(
          StateError('ControlPipeServer isolate exited before becoming ready'),
        );
      }
      exitPort.close();
    });

    uiReceivePort.listen((dynamic message) {
      if (message is List && message.isNotEmpty) {
        final tag = message[0];
        if (tag == 'ready' && message.length == 2 && message[1] is int) {
          if (!readyCompleter.isCompleted) {
            readyCompleter.complete(message[1] as int);
          }
          return;
        }
        if (tag == 'error' && message.length == 2) {
          if (!readyCompleter.isCompleted) {
            readyCompleter.completeError(
              StateError('ControlPipeServer failed: ${message[1]}'),
            );
          }
          return;
        }
        if (tag == 'cmd' &&
            message.length == 3 &&
            message[1] is String &&
            message[2] is SendPort) {
          final wireName = message[1] as String;
          final replyPort = message[2] as SendPort;
          final parsed = ControlCommand.tryParse(wireName);
          if (parsed == null) {
            replyPort.send(
              const ControlResponse.error('unknown_command').encodeLine(),
            );
            return;
          }
          unawaited(() async {
            try {
              final response = await onCommand(parsed);
              replyPort.send(response.encodeLine());
            } catch (_) {
              replyPort.send(
                const ControlResponse.error('invalid_request').encodeLine(),
              );
            }
          }());
        }
      }
    });

    final stopRes = CreateEvent(nullptr, true, false, null);
    if (!stopRes.value.isValid) {
      uiReceivePort.close();
      exitPort.close();
      throw StateError('CreateEvent(stop) failed (${stopRes.error})');
    }
    final stopEventAddress = stopRes.value.address;

    final isolate = await Isolate.spawn<List<Object?>>(
      _pipeServerIsolateMain,
      <Object?>[
        uiReceivePort.sendPort,
        pipeName,
        commandTimeout.inMilliseconds,
        stopEventAddress,
      ],
      onExit: exitPort.sendPort,
      debugName: 'blink_control_pipe',
    );

    try {
      await readyCompleter.future.timeout(startTimeout);
      return ControlPipeServer._(
        pipeName: pipeName,
        isolate: isolate,
        uiReceivePort: uiReceivePort,
        isolateExited: exitCompleter.future,
        stopEventAddress: stopEventAddress,
      );
    } catch (_) {
      SetEvent(HANDLE(Pointer<Void>.fromAddress(stopEventAddress)));
      try {
        await exitCompleter.future.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        isolate.kill(priority: Isolate.immediate);
        try {
          await exitCompleter.future.timeout(const Duration(seconds: 1));
        } catch (_) {}
      }
      CloseHandle(HANDLE(Pointer<Void>.fromAddress(stopEventAddress)));
      uiReceivePort.close();
      exitPort.close();
      rethrow;
    }
  }

  /// Signals the pipe isolate to stop, waits cleanly for handle cleanup, and
  /// closes the isolate ports and stop event.
  Future<void> stop() async {
    if (_stopped) {
      return;
    }
    _stopped = true;

    final stopHandle = HANDLE(Pointer<Void>.fromAddress(_stopEventAddress));
    if (stopHandle.isValid) {
      SetEvent(stopHandle);
    }

    try {
      await _isolateExited.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      _isolate.kill(priority: Isolate.immediate);
      try {
        await _isolateExited.timeout(const Duration(seconds: 1));
      } catch (_) {}
    } finally {
      if (stopHandle.isValid) {
        CloseHandle(stopHandle);
      }
      _uiReceivePort.close();
    }
  }
}

Future<void> _pipeServerIsolateMain(List<Object?> args) async {
  final uiSendPort = args[0]! as SendPort;
  final pipeName = args[1]! as String;
  final commandTimeoutMs = args[2]! as int;
  final stopEventAddress = args[3]! as int;

  final stopEvent = HANDLE(Pointer<Void>.fromAddress(stopEventAddress));
  CurrentUserSecurityAttributes? security;
  HANDLE? ioEvent;
  HANDLE? pipe;
  Pointer<Utf16> pipeNamePtr = nullptr;
  Pointer<IoStatusBlock> iosb = nullptr;
  Pointer<IoStatusBlock> cancelIosb = nullptr;
  Pointer<Pointer<Void>> waitHandles = nullptr;
  Pointer<Uint8> readBuf = nullptr;
  var sentReady = false;

  try {
    final ioRes = CreateEvent(nullptr, true, false, null);
    if (!ioRes.value.isValid) {
      uiSendPort.send(<Object?>[
        'error',
        'CreateEvent(io) failed (${ioRes.error})',
      ]);
      return;
    }
    ioEvent = ioRes.value;

    security = CurrentUserSecurityAttributes.create();
    pipeNamePtr = pipeName.toNativeUtf16();

    final getLastError = BlinkWin32.getLastErrorRaw;
    final createdPipe = CreateNamedPipe(
      PCWSTR(pipeNamePtr),
      PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE | FILE_FLAG_OVERLAPPED,
      PIPE_TYPE_BYTE |
          PIPE_READMODE_BYTE |
          PIPE_WAIT |
          PIPE_REJECT_REMOTE_CLIENTS,
      1,
      4096,
      4096,
      5000,
      security.attributes,
    );
    if (!createdPipe.isValid) {
      final err = getLastError();
      uiSendPort.send(<Object?>[
        'error',
        'CreateNamedPipe("$pipeName") failed ($err)',
      ]);
      return;
    }
    pipe = createdPipe;

    iosb = calloc<IoStatusBlock>();
    cancelIosb = calloc<IoStatusBlock>();
    waitHandles = calloc<Pointer<Void>>(2);
    waitHandles[0] = stopEvent.cast<Void>();
    waitHandles[1] = ioEvent.cast<Void>();
    readBuf = calloc<Uint8>(256);

    sentReady = true;
    uiSendPort.send(<Object?>['ready', stopEventAddress]);

    while (true) {
      // Check if stop was already signaled before waiting for next client.
      final preCheck = WaitForSingleObject(stopEvent, 0);
      if (preCheck.value == WAIT_OBJECT_0) {
        break;
      }

      // Listen for the next client using NtFsControlFile(FSCTL_PIPE_LISTEN),
      // which returns NTSTATUS directly and never depends on GetLastError().
      _resetNtIo(iosb, ioEvent);
      var listenStatus = BlinkWin32.ntFsControlFile(
        pipe.cast<Void>(),
        ioEvent.cast<Void>(),
        nullptr,
        nullptr,
        iosb,
        kFsctlPipeListen,
        nullptr,
        0,
        nullptr,
        0,
      );
      if (listenStatus == kStatusPending) {
        final waitRes = WaitForMultipleObjects(2, waitHandles, false, INFINITE);
        if (waitRes.value == WAIT_OBJECT_0) {
          _cancelAndDrainNtIo(pipe, ioEvent, iosb, cancelIosb);
          break;
        }
        if (waitRes.value != WAIT_EVENT(WAIT_OBJECT_0 + 1)) {
          _cancelAndDrainNtIo(pipe, ioEvent, iosb, cancelIosb);
          continue;
        }
        listenStatus = iosb.ref.ntStatus;
      }
      if (listenStatus != kStatusSuccess &&
          listenStatus != kStatusPipeConnected) {
        DisconnectNamedPipe(pipe);
        continue;
      }

      // Connected: read one line (capped to kMaxControlLineBytes + 1).
      final lineRead = _readClientLineOverlapped(
        pipe: pipe,
        ioEvent: ioEvent,
        iosb: iosb,
        cancelIosb: cancelIosb,
        waitHandles: waitHandles,
        readBuf: readBuf,
      );

      if (lineRead.stopRequested) {
        DisconnectNamedPipe(pipe);
        break;
      }

      String responseLine;
      if (lineRead.timedOut || lineRead.ioError) {
        responseLine = const ControlResponse.error('invalid_request')
            .encodeLine();
      } else {
        final parsed = parseControlRequestBytes(lineRead.bytes);
        if (!parsed.isValid) {
          responseLine = parsed.errorResponse!.encodeLine();
        } else {
          final replyPort = ReceivePort();
          uiSendPort.send(<Object?>[
            'cmd',
            parsed.command!.wireName,
            replyPort.sendPort,
          ]);
          try {
            final reply = await replyPort.first.timeout(
              Duration(milliseconds: commandTimeoutMs),
            );
            responseLine = reply is String
                ? reply
                : const ControlResponse.error('invalid_request').encodeLine();
          } on TimeoutException {
            responseLine = const ControlResponse.error('busy').encodeLine();
          } finally {
            replyPort.close();
          }
        }
      }

      final wrote = _writeClientLineOverlapped(
        pipe: pipe,
        ioEvent: ioEvent,
        iosb: iosb,
        cancelIosb: cancelIosb,
        waitHandles: waitHandles,
        responseLine: responseLine,
      );
      var stopRequested = false;
      if (wrote) {
        // Wait for the client to read the response and close its pipe handle
        // (while draining any unread oversized request bytes so clients never
        // deadlock), bounded by timeout and stopEvent.
        stopRequested = _waitForClientDisconnectOverlapped(
          pipe: pipe,
          ioEvent: ioEvent,
          iosb: iosb,
          cancelIosb: cancelIosb,
          waitHandles: waitHandles,
          readBuf: readBuf,
        );
      }
      DisconnectNamedPipe(pipe);
      if (stopRequested) {
        break;
      }
    }
  } catch (error) {
    if (!sentReady) {
      uiSendPort.send(<Object?>['error', '$error']);
    }
  } finally {
    if (pipe != null && pipe.isValid) {
      CloseHandle(pipe);
    }
    if (ioEvent != null && ioEvent.isValid) {
      CloseHandle(ioEvent);
    }
    security?.dispose();
    if (pipeNamePtr != nullptr) {
      calloc.free(pipeNamePtr);
    }
    if (iosb != nullptr) {
      calloc.free(iosb);
    }
    if (cancelIosb != nullptr) {
      calloc.free(cancelIosb);
    }
    if (waitHandles != nullptr) {
      calloc.free(waitHandles);
    }
    if (readBuf != nullptr) {
      calloc.free(readBuf);
    }
  }
}

class _PipeLineRead {
  const _PipeLineRead({
    required this.bytes,
    this.stopRequested = false,
    this.timedOut = false,
    this.ioError = false,
  });

  final List<int> bytes;
  final bool stopRequested;
  final bool timedOut;
  final bool ioError;
}

bool _isPipeEofStatus(int status) =>
    status == kStatusPipeBroken ||
    status == kStatusEndOfFile ||
    status == kStatusPipeClosing;

void _resetNtIo(Pointer<IoStatusBlock> iosb, HANDLE ioEvent) {
  ResetEvent(ioEvent);
  iosb.ref
    ..statusRaw = 0
    ..information = 0;
}

void _cancelAndDrainNtIo(
  HANDLE pipe,
  HANDLE ioEvent,
  Pointer<IoStatusBlock> iosb,
  Pointer<IoStatusBlock> cancelIosb,
) {
  cancelIosb.ref
    ..statusRaw = 0
    ..information = 0;
  BlinkWin32.ntCancelIoFileEx(pipe.cast<Void>(), iosb, cancelIosb);
  // Only called after an Nt* I/O syscall returned STATUS_PENDING, so the
  // kernel is guaranteed to signal `ioEvent` once the pending IRP finishes or
  // cancels. Wait before reusing or freeing `iosb` and associated buffers.
  WaitForSingleObject(ioEvent, INFINITE);
}

_PipeLineRead _readClientLineOverlapped({
  required HANDLE pipe,
  required HANDLE ioEvent,
  required Pointer<IoStatusBlock> iosb,
  required Pointer<IoStatusBlock> cancelIosb,
  required Pointer<Pointer<Void>> waitHandles,
  required Pointer<Uint8> readBuf,
}) {
  final buffer = BytesBuilder(copy: false);
  const limit = kMaxControlLineBytes + 1;
  const timeoutMs = 10000;
  final watch = Stopwatch()..start();

  while (buffer.length < limit) {
    final remainingMs = timeoutMs - watch.elapsedMilliseconds;
    if (remainingMs <= 0) {
      return _PipeLineRead(bytes: buffer.takeBytes(), timedOut: true);
    }

    _resetNtIo(iosb, ioEvent);
    var status = BlinkWin32.ntReadFile(
      pipe.cast<Void>(),
      ioEvent.cast<Void>(),
      nullptr,
      nullptr,
      iosb,
      readBuf.cast<Void>(),
      256,
      nullptr,
      nullptr,
    );

    if (status == kStatusPending) {
      final waitRes = WaitForMultipleObjects(
        2,
        waitHandles,
        false,
        remainingMs.clamp(1, timeoutMs),
      );
      if (waitRes.value == WAIT_OBJECT_0) {
        _cancelAndDrainNtIo(pipe, ioEvent, iosb, cancelIosb);
        return _PipeLineRead(bytes: buffer.takeBytes(), stopRequested: true);
      }
      if (waitRes.value == WAIT_TIMEOUT) {
        _cancelAndDrainNtIo(pipe, ioEvent, iosb, cancelIosb);
        return _PipeLineRead(bytes: buffer.takeBytes(), timedOut: true);
      }
      if (waitRes.value != WAIT_EVENT(WAIT_OBJECT_0 + 1)) {
        _cancelAndDrainNtIo(pipe, ioEvent, iosb, cancelIosb);
        return _PipeLineRead(bytes: buffer.takeBytes(), ioError: true);
      }
      status = iosb.ref.ntStatus;
    }

    if (_isPipeEofStatus(status)) {
      return _PipeLineRead(bytes: buffer.takeBytes());
    }
    if (status != kStatusSuccess) {
      return _PipeLineRead(bytes: buffer.takeBytes(), ioError: true);
    }

    final count = iosb.ref.information;
    if (count <= 0) {
      return _PipeLineRead(bytes: buffer.takeBytes());
    }

    final chunk = readBuf.asTypedList(count);
    final nlIndex = chunk.indexOf(0x0A);
    if (nlIndex >= 0) {
      buffer.add(chunk.sublist(0, nlIndex));
      return _PipeLineRead(bytes: buffer.takeBytes());
    }
    buffer.add(chunk);
  }

  // Exceeded kMaxControlLineBytes: return oversized bytes so parser produces
  // `invalid_request` deterministically.
  return _PipeLineRead(bytes: buffer.takeBytes());
}

bool _writeClientLineOverlapped({
  required HANDLE pipe,
  required HANDLE ioEvent,
  required Pointer<IoStatusBlock> iosb,
  required Pointer<IoStatusBlock> cancelIosb,
  required Pointer<Pointer<Void>> waitHandles,
  required String responseLine,
}) {
  final bytes = utf8.encode(responseLine);
  final outBuf = calloc<Uint8>(bytes.length);
  try {
    outBuf.asTypedList(bytes.length).setAll(0, bytes);
    var offset = 0;
    while (offset < bytes.length) {
      _resetNtIo(iosb, ioEvent);
      final remaining = bytes.length - offset;
      var status = BlinkWin32.ntWriteFile(
        pipe.cast<Void>(),
        ioEvent.cast<Void>(),
        nullptr,
        nullptr,
        iosb,
        (outBuf + offset).cast<Void>(),
        remaining,
        nullptr,
        nullptr,
      );
      if (status == kStatusPending) {
        final waitRes = WaitForMultipleObjects(2, waitHandles, false, 5000);
        if (waitRes.value != WAIT_EVENT(WAIT_OBJECT_0 + 1)) {
          _cancelAndDrainNtIo(pipe, ioEvent, iosb, cancelIosb);
          return false;
        }
        status = iosb.ref.ntStatus;
      }
      if (status != kStatusSuccess) {
        return false;
      }
      final written = iosb.ref.information;
      if (written <= 0) {
        return false;
      }
      offset += written;
    }
    return true;
  } finally {
    calloc.free(outBuf);
  }
}

/// Waits for the connected client to finish reading the queued reply and close
/// its pipe handle, while discarding up to 64 KiB of any trailing inbound
/// bytes (for example from an oversized request) so the client cannot block.
///
/// Returns `true` if `stopEvent` was signaled while waiting.
bool _waitForClientDisconnectOverlapped({
  required HANDLE pipe,
  required HANDLE ioEvent,
  required Pointer<IoStatusBlock> iosb,
  required Pointer<IoStatusBlock> cancelIosb,
  required Pointer<Pointer<Void>> waitHandles,
  required Pointer<Uint8> readBuf,
}) {
  const maxDrainBytes = 64 * 1024;
  const timeoutMs = 2000;
  final watch = Stopwatch()..start();
  var drainedBytes = 0;

  while (drainedBytes < maxDrainBytes) {
    final remainingMs = timeoutMs - watch.elapsedMilliseconds;
    if (remainingMs <= 0) {
      return false;
    }

    _resetNtIo(iosb, ioEvent);
    var status = BlinkWin32.ntReadFile(
      pipe.cast<Void>(),
      ioEvent.cast<Void>(),
      nullptr,
      nullptr,
      iosb,
      readBuf.cast<Void>(),
      256,
      nullptr,
      nullptr,
    );
    if (status == kStatusPending) {
      final waitRes = WaitForMultipleObjects(
        2,
        waitHandles,
        false,
        remainingMs.clamp(1, timeoutMs),
      );
      if (waitRes.value == WAIT_OBJECT_0) {
        _cancelAndDrainNtIo(pipe, ioEvent, iosb, cancelIosb);
        return true;
      }
      if (waitRes.value != WAIT_EVENT(WAIT_OBJECT_0 + 1)) {
        _cancelAndDrainNtIo(pipe, ioEvent, iosb, cancelIosb);
        return false;
      }
      status = iosb.ref.ntStatus;
    }
    if (status != kStatusSuccess) {
      return false;
    }
    final count = iosb.ref.information;
    if (count <= 0) {
      return false;
    }
    drainedBytes += count;
  }
  return false;
}
