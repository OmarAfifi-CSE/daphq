import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:path/path.dart' as p;
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../cubits/transfer_cubit.dart';
import '../../../cubits/transfer_state.dart';
import '../../../core/app_colors.dart';
import '../../../services/history_service.dart';
import '../../../core/file_utils.dart';
import 'custom_snackbar.dart';
import 'package:open_filex/open_filex.dart';

class HistoryDialog extends StatefulWidget {
  final bool isDesktop;

  const HistoryDialog({super.key, required this.isDesktop});

  static Future<void> show(
    BuildContext context, {
    required bool isDesktop,
  }) async {
    if (isDesktop) {
      return showDialog(
        context: context,
        builder: (context) => const HistoryDialog(isDesktop: true),
      );
    } else {
      return showModalBottomSheet(
        context: context,
        backgroundColor: Colors.transparent,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (context) => const HistoryDialog(isDesktop: false),
      );
    }
  }

  @override
  State<HistoryDialog> createState() => _HistoryDialogState();
}

class _HistoryDialogState extends State<HistoryDialog> {
  final ScrollController _scrollController = ScrollController();
  List<_HistoryItemView> _items = const [];
  bool _isLoading = true;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    _loadData();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadData() async {
    if (!mounted) return;
    final int seq = ++_loadSeq;
    setState(() => _isLoading = true);
    final data = await HistoryService.loadHistory();
    if (!mounted || seq != _loadSeq) return;
    final now = DateTime.now();
    final yesterday = now.subtract(const Duration(days: 1));
    final prepared = data
        .map((entry) => _HistoryItemView.fromEntry(entry, now, yesterday))
        .toList(growable: false);
    setState(() {
      _items = prepared;
      _isLoading = false;
    });
  }

  Future<void> _clearAll() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.dialogBackground,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text(
          'Clear History',
          style: TextStyle(
            color: AppColors.textPrimary,
            fontWeight: FontWeight.w700,
          ),
        ),
        content: const Text(
          'Are you sure you want to clear your transfer history?',
          style: TextStyle(color: AppColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text(
              'Cancel',
              style: TextStyle(color: AppColors.textMuted),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text(
              'Clear',
              style: TextStyle(color: AppColors.danger),
            ),
          ),
        ],
      ),
    );

    if (confirm == true) {
      await HistoryService.clearHistory();
      if (!mounted) return;
      _loadData();
    }
  }

  Future<void> _openFile(String path) async {
    try {
      if (await FileSystemEntity.isDirectory(path)) {
        await _openFolder(path);
        return;
      }
      final result = await OpenFilex.open(path);
      if (result.type == ResultType.noAppToOpen && mounted) {
        CustomSnackBar.show(
          context,
          message: 'No app available to open this file.',
        );
      } else if (result.type != ResultType.done && mounted) {
        CustomSnackBar.show(
          context,
          message: 'Could not open file: ${result.message}',
          backgroundColor: AppColors.danger,
        );
      }
    } catch (_) {
      if (mounted) {
        CustomSnackBar.show(
          context,
          message: 'Could not open file.',
          backgroundColor: AppColors.danger,
        );
      }
    }
  }

  Future<void> _openFolder(String path) async {
    try {
      String targetPath = path;
      if (await FileSystemEntity.isFile(path)) {
        targetPath = p.dirname(path);
      } else if (!await FileSystemEntity.isDirectory(path)) {
        // Fallback to parent directory if folder/file doesn't exist yet on disk
        targetPath = p.dirname(path);
      }

      // Normalize path (very important on Windows to use backslashes instead of mixed forward slashes!)
      targetPath = p.normalize(targetPath);
      if (Platform.isWindows) {
        targetPath = targetPath.replaceAll('/', '\\');
      }

      if (Platform.isWindows) {
        await Process.run('explorer.exe', [targetPath]);
      } else if (Platform.isMacOS) {
        await Process.run('open', [targetPath]);
      } else if (Platform.isLinux) {
        await Process.run('xdg-open', [targetPath]);
      } else if (Platform.isAndroid) {
        const platform = MethodChannel('com.omarafifi.daphq/file_manager');
        await platform.invokeMethod('openFolder', {'path': targetPath});
      }
    } catch (_) {
      if (mounted) {
        CustomSnackBar.show(
          context,
          message: 'Could not open location.',
          backgroundColor: AppColors.danger,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget content;
    if (widget.isDesktop) {
      final screenSize = MediaQuery.sizeOf(context);
      content = Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
        child: RepaintBoundary(
          child: Container(
            width: (screenSize.width - 80.0).clamp(0.0, 500.0).toDouble(),
            height: (screenSize.height - 48.0).clamp(0.0, 600.0).toDouble(),
            decoration: BoxDecoration(
              color: AppColors.background.withAlpha(245),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white.withAlpha(12)),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withAlpha(120),
                  blurRadius: 30,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: _buildMainContent(),
          ),
        ),
      );
    } else {
      // Mobile Bottom Sheet
      content = Container(
        height: MediaQuery.sizeOf(context).height * 0.75,
        decoration: BoxDecoration(
          color: AppColors.background,
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(24),
            topRight: Radius.circular(24),
          ),
          border: Border(
            top: BorderSide(color: Colors.white.withAlpha(12), width: 1.5),
          ),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            children: [
              const SizedBox(height: 10),
              // Bottom sheet drag handle
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: AppColors.textMuted.withAlpha(60),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Expanded(child: _buildMainContent()),
            ],
          ),
        ),
      );
    }

    return BlocListener<TransferCubit, TransferState>(
      listenWhen: (previous, current) {
        final wasActive = previous.isTransferring || previous.isReceivingActive;
        final isActive = current.isTransferring || current.isReceivingActive;
        // Trigger reload when active state transitions to inactive (completion, fail, cancel)
        return wasActive && !isActive;
      },
      listener: (context, state) async {
        await Future.delayed(const Duration(milliseconds: 100));
        if (!mounted) return;
        _loadData();
      },
      child: content,
    );
  }

  Widget _buildMainContent() {
    return Column(
      children: [
        // Header Row
        Padding(
          padding: EdgeInsets.symmetric(
            horizontal: widget.isDesktop ? 20.0 : 20.w,
            vertical: widget.isDesktop ? 16.0 : 16.h,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text(
                  'Transfer History',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.w700,
                    fontSize: widget.isDesktop ? 18 : 18.sp,
                  ),
                ),
              ),
              Row(
                children: [
                  if (_items.isNotEmpty)
                    IconButton(
                      icon: Icon(
                        Icons.delete_sweep_rounded,
                        color: AppColors.textMuted,
                        size: widget.isDesktop ? 22 : 22.sp,
                      ),
                      tooltip: 'Clear history',
                      onPressed: _clearAll,
                    ),
                  IconButton(
                    icon: Icon(
                      Icons.close_rounded,
                      color: AppColors.textMuted,
                      size: widget.isDesktop ? 22 : 22.sp,
                    ),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ],
          ),
        ),
        // Divider
        Container(height: 1, color: Colors.white.withAlpha(8)),
        // History List
        Expanded(
          child: _isLoading
              ? const Center(
                  child: CircularProgressIndicator(color: AppColors.primary),
                )
              : _items.isEmpty
              ? _buildEmptyState()
              : ListView.builder(
                  controller: _scrollController,
                  physics: widget.isDesktop
                      ? const ClampingScrollPhysics()
                      : const BouncingScrollPhysics(),
                  scrollCacheExtent: const ScrollCacheExtent.pixels(300),
                  addAutomaticKeepAlives: false,
                  padding: EdgeInsets.symmetric(
                    horizontal: widget.isDesktop ? 16.0 : 16.w,
                    vertical: 10,
                  ),
                  prototypeItem: _HistoryTile(
                    item: _HistoryItemView.prototype,
                    isDesktop: widget.isDesktop,
                  ),
                  itemCount: _items.length,
                  itemBuilder: (context, index) {
                    final item = _items[index];
                    final String? localPath = item.entry.localPath;
                    return _HistoryTile(
                      key: ValueKey<String>('${item.entry.id}#$index'),
                      item: item,
                      isDesktop: widget.isDesktop,
                      onOpenFile: (item.isSuccess && localPath != null)
                          ? () => _openFile(localPath)
                          : null,
                      onOpenFolder: (item.isSuccess && localPath != null)
                          ? () => _openFolder(localPath)
                          : null,
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: AppColors.primary.withAlpha(8),
            ),
            child: Icon(
              Icons.history_rounded,
              size: widget.isDesktop ? 48 : 48.sp,
              color: AppColors.textMuted.withAlpha(60),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            'No transfers yet',
            style: TextStyle(
              color: AppColors.textMuted,
              fontSize: widget.isDesktop ? 14 : 14.sp,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _HistoryItemView {
  final HistoryEntry entry;
  final IconData fileIcon;
  final String metaLabel;
  final bool isSend;
  final bool isSuccess;
  final Color statusColor;
  final IconData statusIcon;
  final String statusText;

  const _HistoryItemView({
    required this.entry,
    required this.fileIcon,
    required this.metaLabel,
    required this.isSend,
    required this.isSuccess,
    required this.statusColor,
    required this.statusIcon,
    required this.statusText,
  });

  static final _HistoryItemView prototype = _HistoryItemView(
    entry: HistoryEntry(
      id: '__prototype__',
      fileName: 'Prototype_Transfer_Filename_Sample_Line_One\nSecond_Line',
      fileSizeMB: 999.9,
      direction: 'send',
      status: 'success',
      timestamp: 0,
      localPath: 'prototype_path',
    ),
    fileIcon: Icons.insert_drive_file_rounded,
    metaLabel: '999.9 MB • Yesterday',
    isSend: true,
    isSuccess: true,
    statusColor: AppColors.success,
    statusIcon: Icons.check_circle_rounded,
    statusText: 'Completed',
  );

  factory _HistoryItemView.fromEntry(
    HistoryEntry entry,
    DateTime now,
    DateTime yesterday,
  ) {
    final bool isSend = entry.direction == 'send';
    final bool isSuccess = entry.status == 'success';
    final bool isCancelled = entry.status == 'cancelled';

    final Color statusColor;
    final IconData statusIcon;
    final String statusText;
    if (isSuccess) {
      statusColor = AppColors.success;
      statusIcon = Icons.check_circle_rounded;
      statusText = 'Completed';
    } else if (isCancelled) {
      statusColor = const Color(0xFFFFB347);
      statusIcon = Icons.cancel_rounded;
      statusText = 'Cancelled';
    } else {
      statusColor = AppColors.danger;
      statusIcon = Icons.error_rounded;
      statusText = 'Failed';
    }

    final dateLabel = entry.formattedDateAt(now, yesterday: yesterday);
    return _HistoryItemView(
      entry: entry,
      fileIcon: FileUtils.getFileIcon(entry.fileName),
      metaLabel: '${entry.formattedSize} • $dateLabel',
      isSend: isSend,
      isSuccess: isSuccess,
      statusColor: statusColor,
      statusIcon: statusIcon,
      statusText: statusText,
    );
  }
}

class _HistoryTile extends StatelessWidget {
  final _HistoryItemView item;
  final bool isDesktop;
  final VoidCallback? onOpenFile;
  final VoidCallback? onOpenFolder;

  static const Color _cardBgColor = Color(0x0FFFFFFF);
  static const Color _cardBorderColor = Color(0x14FFFFFF);
  static const Color _hoverColor = Color(0x14448AFF);

  const _HistoryTile({
    super.key,
    required this.item,
    required this.isDesktop,
    this.onOpenFile,
    this.onOpenFolder,
  });

  @override
  Widget build(BuildContext context) {
    final Color accentColor = item.isSend
        ? AppColors.primary
        : AppColors.success;

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: _cardBgColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: _cardBorderColor),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            splashFactory: InkRipple.splashFactory,
            hoverColor: _hoverColor,
            onTap: onOpenFile,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: isDesktop ? 14.0 : 12.w,
                vertical: 10,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: accentColor.withAlpha(15),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: accentColor.withAlpha(30)),
                        ),
                        child: Icon(
                          item.fileIcon,
                          color: accentColor,
                          size: isDesktop ? 22 : 20.sp,
                        ),
                      ),
                      Positioned(
                        bottom: -4,
                        right: -4,
                        child: Container(
                          padding: const EdgeInsets.all(3),
                          decoration: BoxDecoration(
                            color: accentColor,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: AppColors.background,
                              width: 2.5,
                            ),
                          ),
                          child: Icon(
                            item.isSend
                                ? Icons.arrow_upward_rounded
                                : Icons.arrow_downward_rounded,
                            color: Colors.white,
                            size: isDesktop ? 10 : 9.sp,
                          ),
                        ),
                      ),
                    ],
                  ),
                  SizedBox(width: isDesktop ? 16 : 14.w),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.entry.fileName,
                          style: TextStyle(
                            color: AppColors.textPrimary,
                            fontWeight: FontWeight.w600,
                            fontSize: isDesktop ? 14 : 14.sp,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          item.metaLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppColors.textMuted,
                            fontSize: isDesktop ? 12 : 11.sp,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: item.statusColor.withAlpha(15),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                item.statusIcon,
                                color: item.statusColor,
                                size: isDesktop ? 11 : 11.sp,
                              ),
                              const SizedBox(width: 4),
                              Flexible(
                                child: Text(
                                  item.statusText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: item.statusColor,
                                    fontSize: isDesktop ? 10 : 10.sp,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (onOpenFolder != null)
                    IconButton(
                      icon: Icon(
                        Icons.folder_open_rounded,
                        color: AppColors.primaryLight.withAlpha(120),
                        size: isDesktop ? 20 : 20.sp,
                      ),
                      tooltip: 'Show in folder',
                      onPressed: onOpenFolder,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
