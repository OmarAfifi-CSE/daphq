import 'dart:async';
import 'package:material_ui/material_ui.dart';
import '../../../core/app_colors.dart';

class CustomSnackBar {
  static OverlayEntry? _entry;
  static final ValueNotifier<SnackBarData?> _dataNotifier = ValueNotifier(null);

  static void show(
    BuildContext context, {
    required String message,
    Color backgroundColor = AppColors.snackBarBackground,
    Duration duration = const Duration(seconds: 4),
    SnackBarAction? action,
  }) {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;

    final current = _dataNotifier.value;
    // If the same message is already actively mounted with the same style/action,
    // refresh its auto-dismiss timer without flashing a full hide/show cycle.
    if (_entry != null &&
        _entry!.mounted &&
        current != null &&
        current.message == message &&
        current.backgroundColor == backgroundColor &&
        current.action?.label == action?.label) {
      _dataNotifier.value = SnackBarData(
        message: message,
        backgroundColor: backgroundColor,
        duration: duration,
        action: action,
      );
      return;
    }

    _dataNotifier.value = SnackBarData(
      message: message,
      backgroundColor: backgroundColor,
      duration: duration,
      action: action,
    );

    if (_entry == null || !_entry!.mounted) {
      late final OverlayEntry createdEntry;
      createdEntry = OverlayEntry(
        builder: (context) => _GlobalSnackBarWidget(
          notifier: _dataNotifier,
          onDismiss: () {
            if (identical(_entry, createdEntry)) {
              _entry = null;
            }
            if (createdEntry.mounted) {
              createdEntry.remove();
            }
            createdEntry.dispose();
          },
        ),
      );
      _entry = createdEntry;
      overlay.insert(createdEntry);
    }
  }

  static void hide() {
    _dataNotifier.value = null;
  }
}

class SnackBarData {
  static int _nextId = 0;

  final int id;
  final String message;
  final Color backgroundColor;
  final Duration duration;
  final SnackBarAction? action;

  SnackBarData({
    required this.message,
    required this.backgroundColor,
    required this.duration,
    this.action,
  }) : id = ++_nextId;
}

class _GlobalSnackBarWidget extends StatefulWidget {
  final ValueNotifier<SnackBarData?> notifier;
  final VoidCallback onDismiss;

  const _GlobalSnackBarWidget({
    required this.notifier,
    required this.onDismiss,
  });

  @override
  State<_GlobalSnackBarWidget> createState() => _GlobalSnackBarWidgetState();
}

class _GlobalSnackBarWidgetState extends State<_GlobalSnackBarWidget>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _animation;
  SnackBarData? _currentData;
  bool _isVisible = false;
  Timer? _dismissTimer;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
    _animation = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeOutBack,
    );

    widget.notifier.addListener(_onDataChanged);
    _onDataChanged(fromInit: true);
  }

  void _onDataChanged({bool fromInit = false}) {
    final newData = widget.notifier.value;
    _dismissTimer?.cancel();
    _dismissTimer = null;

    if (newData == null) {
      if (_isVisible) {
        _isVisible = false;
        _controller.reverse().then((_) {
          if (mounted && widget.notifier.value == null) {
            widget.onDismiss();
          }
        });
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && widget.notifier.value == null) {
            widget.onDismiss();
          }
        });
      }
      return;
    }

    if (fromInit) {
      _currentData = newData;
    } else if (mounted) {
      setState(() => _currentData = newData);
    }

    if (!_isVisible) {
      _isVisible = true;
      _controller.forward();
    }

    // Auto-dismiss logic
    final int shownId = newData.id;
    _dismissTimer = Timer(newData.duration, () {
      if (mounted && widget.notifier.value?.id == shownId) {
        widget.notifier.value = null;
      }
    });
  }

  @override
  void dispose() {
    _dismissTimer?.cancel();
    _dismissTimer = null;
    widget.notifier.removeListener(_onDataChanged);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _animation,
      builder: (context, child) {
        if (_controller.isDismissed && widget.notifier.value == null) {
          return const SizedBox.shrink();
        }
        return Positioned(
          bottom: 50,
          left: 20,
          right: 20,
          child: Transform.translate(
            offset: Offset(0, -10 * (1 - _animation.value)),
            child: Opacity(
              opacity: _animation.value.clamp(0.0, 1.0),
              child: Transform.scale(
                scale: 0.9 + (0.1 * _animation.value),
                child: RepaintBoundary(child: child),
              ),
            ),
          ),
        );
      },
      child: _currentData == null
          ? const SizedBox.shrink()
          : Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Material(
                  color: Colors.transparent,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      color: _currentData!.backgroundColor,
                      borderRadius: BorderRadius.circular(16),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withAlpha(77),
                          blurRadius: 15,
                          offset: const Offset(0, 8),
                        ),
                      ],
                      border: Border.all(
                        color: Colors.white.withAlpha(26),
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _currentData!.message,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              decoration: TextDecoration.none,
                            ),
                          ),
                        ),
                        if (_currentData!.action != null) ...[
                          const SizedBox(width: 4),
                          TextButton(
                            style: TextButton.styleFrom(padding: EdgeInsets.zero),
                            onPressed: () {
                              _currentData!.action!.onPressed();
                              widget.notifier.value = null;
                            },
                            child: Text(
                              _currentData!.action!.label,
                              style: TextStyle(
                                color:
                                    _currentData!.action!.textColor ??
                                    Colors.blueAccent,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
    );
  }
}
