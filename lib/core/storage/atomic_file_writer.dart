import 'dart:async';
import 'dart:io';

/// Serializes asynchronous read-modify-write operations in FIFO order so
/// concurrent file store mutations never interleave or race on rename.
class AsyncSerialQueue {
  Future<void> _tail = Future<void>.value();

  Future<T> enqueue<T>(Future<T> Function() operation) {
    final completer = Completer<T>();
    // Run the serialization chain on the root zone so an abandoned caller
    // zone (e.g. a disposed FakeAsync widget test) can never stall `_tail`
    // while `completer.future` still resumes in the caller's own zone.
    _tail = Zone.root.run(() {
      return _tail.then((_) async {
        try {
          completer.complete(await operation());
        } catch (e, st) {
          completer.completeError(e, st);
        }
      });
    });
    return completer.future;
  }
}

/// Crash-safe, cross-platform atomic file writer (`.tmp -> .bak -> rename`)
/// that handles Windows NTFS rename-over-existing semantics with rollback and
/// `.bak` crash recovery on read.
class AtomicFileWriter {
  AtomicFileWriter._();

  static int _tmpSeq = 0;

  static Future<void> writeString(
    File target,
    String contents, {
    bool flush = true,
  }) async {
    final parent = target.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }

    final int seq = ++_tmpSeq;
    final tmp = File(
      '${target.path}.tmp.${DateTime.now().microsecondsSinceEpoch}.$seq',
    );
    try {
      await tmp.writeAsString(contents, flush: flush);
      try {
        await tmp.rename(target.path);
        return;
      } on FileSystemException {
        final bak = File('${target.path}.bak');
        if (await bak.exists()) {
          try {
            await bak.delete();
          } catch (_) {}
        }
        final bool hadTarget = await target.exists();
        if (hadTarget) {
          await target.rename(bak.path);
        }
        try {
          await tmp.rename(target.path);
          if (await bak.exists()) {
            try {
              await bak.delete();
            } catch (_) {}
          }
        } catch (_) {
          if (hadTarget && !await target.exists() && await bak.exists()) {
            try {
              await bak.rename(target.path);
            } catch (_) {}
          }
          rethrow;
        }
      }
    } catch (_) {
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Reads [target] as a UTF-8 string, restoring `${target.path}.bak` first
  /// if a prior process crash occurred during the Windows NTFS rename swap.
  /// Returns `null` when neither [target] nor its `.bak` exists.
  static Future<String?> readStringRecoveringBackup(File target) async {
    if (await target.exists()) {
      return target.readAsString();
    }
    final bak = File('${target.path}.bak');
    if (await bak.exists()) {
      try {
        await bak.rename(target.path);
        return await target.readAsString();
      } catch (_) {
        if (await bak.exists()) {
          return await bak.readAsString();
        }
      }
    }
    return null;
  }

  /// Deletes [path] if it exists, ignoring filesystem races or permission errors.
  static Future<void> safeDeleteFile(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) {
        await f.delete();
      }
    } catch (_) {}
  }
}
