part of 'transfer_cubit.dart';

/// File/folder selection, drag-and-drop/OS-share intake, and picker helpers for
/// [TransferCubit].
extension _TransferCubitSelection on TransferCubit {
  Future<void> _addExternalFilesImpl(List<String> paths) async {
    if (paths.isEmpty) return;
    final bool showSpinner = paths.length > 20;
    if (showSpinner) {
      _safeEmit(state.copyWith(isAddingFiles: true));
    }

    try {
      final List<String> cleanedPaths = [];
      for (final path in paths) {
        var cleaned = path.trim();
        if (cleaned.startsWith('"')) cleaned = cleaned.substring(1);
        if (cleaned.endsWith('"')) {
          cleaned = cleaned.substring(0, cleaned.length - 1);
        }
        cleanedPaths.add(cleaned);
      }

      final List<String> validPaths = [];
      final Map<String, bool> newDirs = {};

      const int chunkSize = 50;
      for (int i = 0; i < cleanedPaths.length; i += chunkSize) {
        final chunk = cleanedPaths.skip(i).take(chunkSize);
        await Future.wait(
          chunk.map((itemPath) async {
            final type = await FileSystemEntity.type(itemPath);
            if (type != FileSystemEntityType.notFound) {
              validPaths.add(itemPath);
              newDirs[itemPath] = type == FileSystemEntityType.directory;
            }
          }),
        );
        // Yield to event loop so desktop/mobile UI frames stay responsive.
        await Future.delayed(Duration.zero);
      }

      if (validPaths.isNotEmpty) {
        final updatedDirs = Map<String, bool>.from(state.selectedPathsIsDir)
          ..addAll(newDirs);
        final bool dismissIdleProgress =
            state.showProgressView &&
            !state.isTransferring &&
            !state.isReceivingActive;
        _safeEmit(
          state.copyWith(
            selectedPaths: {...state.selectedPaths, ...validPaths}.toList(),
            selectedPathsIsDir: updatedDirs,
            showProgressView: dismissIdleProgress
                ? false
                : state.showProgressView,
            canRetryLastSend: dismissIdleProgress
                ? false
                : state.canRetryLastSend,
          ),
        );
      }
    } catch (e) {
      _safeEmit(
        state.copyWith(errorMessage: 'Error adding external files: $e'),
      );
    } finally {
      if (showSpinner) {
        _safeEmit(state.copyWith(isAddingFiles: false));
      }
    }
  }

  void _setExternalShareAddingImpl(bool adding) {
    if (isClosed || state.isAddingFiles == adding) return;
    _safeEmit(state.copyWith(isAddingFiles: adding));
  }

  void _reportShareCopyErrorImpl(String fileName) {
    _safeEmit(
      state.copyWith(
        errorMessage:
            'Could not copy "$fileName" from the share. Please try sharing it again.',
      ),
    );
  }

  Future<void> _addSelectedPathsImpl(
    List<String> paths, {
    bool showLoading = true,
  }) async {
    if (paths.isEmpty) return;

    if (showLoading) {
      _safeEmit(state.copyWith(isAddingFiles: true));
    }

    final currentRevision = _sessionRevision;

    try {
      final Map<String, bool> newDirs = {};

      // Give UI a chance to render the loading spinner before inspecting disk.
      if (showLoading) {
        await Future.delayed(const Duration(milliseconds: 50));
      }

      const int chunkSize = 50;
      for (int i = 0; i < paths.length; i += chunkSize) {
        if (_sessionRevision != currentRevision) return;

        final chunk = paths.skip(i).take(chunkSize);
        await Future.wait(
          chunk.map((itemPath) async {
            newDirs[itemPath] = await FileSystemEntity.isDirectory(itemPath);
          }),
        );
        await Future.delayed(Duration.zero);
      }

      if (_sessionRevision != currentRevision) return;

      final newPathsSet = {...state.selectedPaths, ...paths};
      final newList = newPathsSet.toList();
      final updatedDirs = Map<String, bool>.from(state.selectedPathsIsDir)
        ..addAll(newDirs);
      final bool dismissIdleProgress =
          state.showProgressView &&
          !state.isTransferring &&
          !state.isReceivingActive;

      _safeEmit(
        state.copyWith(
          selectedPaths: newList,
          selectedPathsIsDir: updatedDirs,
          showProgressView: dismissIdleProgress
              ? false
              : state.showProgressView,
          canRetryLastSend: dismissIdleProgress
              ? false
              : state.canRetryLastSend,
        ),
      );
    } catch (e) {
      debugPrint('TransferCubit: addSelectedPaths failed: $e');
    } finally {
      if (showLoading && _sessionRevision == currentRevision) {
        _safeEmit(state.copyWith(isAddingFiles: false));
      }
    }
  }

  void _removeSelectedPathImpl(String path) {
    final newList = List<String>.from(state.selectedPaths)..remove(path);
    final newDirs = Map<String, bool>.from(state.selectedPathsIsDir)
      ..remove(path);
    _safeEmit(
      state.copyWith(selectedPaths: newList, selectedPathsIsDir: newDirs),
    );
  }

  void _clearSelectionImpl() {
    _sessionRevision++;
    _lastAttemptedSendPaths = null;
    _lastAttemptedSendPeer = null;
    _lastAttemptedTargetIp = null;
    if (Platform.isAndroid) {
      AndroidShareIntakeService.cancel();
    }
    _safeEmit(state.copyWith(clearSelection: true, canRetryLastSend: false));
  }

  Future<void> _pickItemsImpl(FileType type) async {
    if (_isNativePickerOpen) return;
    _isNativePickerOpen = true;
    try {
      if (Platform.isAndroid) {
        final nativePaths = await AndroidNativeFilePicker.pickFiles(type: type);
        if (nativePaths != null) {
          if (nativePaths.isNotEmpty) {
            await addSelectedPaths(
              nativePaths,
              showLoading: nativePaths.length > 20,
            );
          }
          return;
        }
      }

      String? initialDirectory;

      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        final home =
            Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
        if (home != null) {
          if (type == FileType.image) {
            initialDirectory = p.join(home, 'Pictures');
          } else if (type == FileType.video) {
            initialDirectory = p.join(
              home,
              Platform.isMacOS ? 'Movies' : 'Videos',
            );
          }
        }
      }

      final files = await FilePicker.pickFiles(
        type: (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
            ? FileType.any
            : type,
        initialDirectory: initialDirectory,
      );

      if (files.isNotEmpty) {
        await addSelectedPaths(
          files.map((file) => file.path).whereType<String>().toList(),
          showLoading: files.length > 20,
        );
      }
    } catch (e) {
      _safeEmit(state.copyWith(errorMessage: 'Error picking files: $e'));
    } finally {
      _isNativePickerOpen = false;
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        await DesktopWindowHelper.focus();
      }
      if (state.isAddingFiles) {
        _safeEmit(state.copyWith(isAddingFiles: false));
      }
    }
  }

  Future<void> _pickFolderImpl() async {
    if (_isNativePickerOpen) return;
    _isNativePickerOpen = true;
    try {
      final uri = await FilePicker.pickDirectory();
      if (uri != null) {
        final path = resolvePickedDirectoryPath(uri);
        if (path == null || !Directory(path).existsSync()) {
          _safeEmit(
            state.copyWith(
              errorMessage:
                  "This folder can't be accessed directly. Please choose a local folder on device storage.",
            ),
          );
        } else {
          await addSelectedPaths([path], showLoading: false);
        }
      }
    } catch (e) {
      _safeEmit(state.copyWith(errorMessage: 'Error picking folder: $e'));
    } finally {
      _isNativePickerOpen = false;
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        await DesktopWindowHelper.focus();
      }
      if (state.isAddingFiles) {
        _safeEmit(state.copyWith(isAddingFiles: false));
      }
    }
  }
}
