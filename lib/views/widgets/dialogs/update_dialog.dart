import 'dart:async';

import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/app_colors.dart';
import '../../../core/app_constants.dart';
import '../../../core/responsive_utils.dart';
import '../../../services/update_service.dart';
import '../common/dialog_header.dart';
import '../common/glass_dialog_shell.dart';

class UpdateDialog extends StatefulWidget {
  final String newVersion;
  final String whatsNew;
  final String downloadUrl;

  /// URL of the sibling `.sha256` release asset for [downloadUrl].
  final String expectedSha256Url;
  final bool isDesktop;

  const UpdateDialog({
    super.key,
    required this.newVersion,
    required this.whatsNew,
    required this.downloadUrl,
    this.expectedSha256Url = '',
    required this.isDesktop,
  });

  static Future<void> show(
    BuildContext context, {
    required UpdateReleaseInfo release,
    required bool isDesktop,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => UpdateDialog(
        newVersion: release.versionTag,
        whatsNew: release.releaseNotes,
        downloadUrl: release.downloadUrl,
        expectedSha256Url: release.expectedSha256Url,
        isDesktop: isDesktop,
      ),
    );
  }

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  final UpdateDownloadController _downloadController =
      UpdateDownloadController();

  @override
  void dispose() {
    _downloadController.dispose();
    super.dispose();
  }

  Future<void> _launchUpdateUrlFallback() async {
    final Uri url = Uri.parse(AppConstants.websiteUrl);
    try {
      await launchUrl(url, mode: LaunchMode.externalApplication);
    } catch (_) {}
  }

  Future<void> _startDownload() async {
    final shouldDismiss = await _downloadController.downloadAndInstall(
      downloadUrl: widget.downloadUrl,
      expectedSha256Url: widget.expectedSha256Url,
    );
    if (shouldDismiss && mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final Size viewport = MediaQuery.sizeOf(context);
    final double viewportWidth = viewport.width;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_downloadController.snapshot.isDownloading && mounted) {
          Navigator.of(context).pop();
        }
      },
      child: GlassDialogShell(
        borderRadius: 20.rr(widget.isDesktop),
        blurSigma: 16,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        constraints: BoxConstraints(
          maxWidth: widget.isDesktop ? 500 : viewportWidth,
          maxHeight: viewport.height * 0.85,
        ),
        padding: EdgeInsets.all(widget.isDesktop ? 24.rw(true) : 20.rw(false)),
        shadowAlpha: 10,
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DialogHeader(
                icon: Icons.system_update_alt,
                title: 'Update Available',
                subtitle: 'Version ${widget.newVersion} is now available.',
                iconSize: 24.0.rx(widget.isDesktop),
                iconPadding: 10.rr(widget.isDesktop),
                iconBorderRadius: 12.rr(widget.isDesktop),
                titleFontSize: 18.0.rx(widget.isDesktop),
                subtitleFontSize: 13.0.rx(widget.isDesktop),
                gap: 14.0.rw(widget.isDesktop),
              ),
              SizedBox(height: 20.0.rh(widget.isDesktop)),
              Text(
                "What's New:",
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontWeight: FontWeight.w700,
                  fontSize: 15.0.rx(widget.isDesktop),
                ),
              ),
              SizedBox(height: 10.0.rh(widget.isDesktop)),
              _ReleaseNotesPanel(
                whatsNew: widget.whatsNew,
                isDesktop: widget.isDesktop,
                viewportWidth: viewportWidth,
                viewportHeight: viewport.height,
              ),
              SizedBox(height: 24.0.rh(widget.isDesktop)),
              RepaintBoundary(
                child: StreamBuilder<UpdateDownloadSnapshot>(
                  initialData: _downloadController.snapshot,
                  stream: _downloadController.stream,
                  builder: (context, snapshot) {
                    final state = snapshot.data ?? UpdateDownloadSnapshot.idle;
                    return _UpdateActionFooter(
                      state: state,
                      isDesktop: widget.isDesktop,
                      onStartDownload: _startDownload,
                      onCancelDownload: _downloadController.cancel,
                      onLaunchWebsiteFallback: _launchUpdateUrlFallback,
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReleaseNotesPanel extends StatelessWidget {
  final String whatsNew;
  final bool isDesktop;
  final double viewportWidth;
  final double viewportHeight;

  const _ReleaseNotesPanel({
    required this.whatsNew,
    required this.isDesktop,
    required this.viewportWidth,
    required this.viewportHeight,
  });

  @override
  Widget build(BuildContext context) {
    final double targetMax = isDesktop ? 350.rh(true) : 380.rh(false);
    final double maxHeight = (viewportHeight * 0.38)
        .clamp(110.0, targetMax.clamp(110.0, 420.0))
        .toDouble();
    return Container(
      width: viewportWidth,
      constraints: BoxConstraints(maxHeight: maxHeight),
      padding: EdgeInsets.all(14.0.rw(isDesktop)),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(6),
        borderRadius: BorderRadius.circular(12.0.rr(isDesktop)),
        border: Border.all(color: Colors.white.withAlpha(8)),
      ),
      child: SingleChildScrollView(
        physics: const BouncingScrollPhysics(),
        child: MarkdownBody(
          data: whatsNew,
          onTapLink: (_, href, _) {
            if (href == null || href.isEmpty) return;
            final uri = Uri.tryParse(href);
            if (uri != null &&
                (uri.scheme == 'https' || uri.scheme == 'http')) {
              unawaited(
                launchUrl(
                  uri,
                  mode: LaunchMode.externalApplication,
                ).catchError((_) => false),
              );
            }
          },
          styleSheet: _buildMarkdownStyleSheet(isDesktop),
        ),
      ),
    );
  }

  static MarkdownStyleSheet _buildMarkdownStyleSheet(bool isDesktop) {
    return MarkdownStyleSheet(
      p: TextStyle(
        color: AppColors.textSecondary,
        fontSize: 13.0.rx(isDesktop),
        height: 1.5,
      ),
      a: TextStyle(
        color: AppColors.primaryLight,
        fontSize: 13.0.rx(isDesktop),
        decoration: TextDecoration.underline,
      ),
      em: TextStyle(
        color: AppColors.textSecondary,
        fontStyle: FontStyle.italic,
        fontSize: 13.0.rx(isDesktop),
      ),
      del: TextStyle(
        color: AppColors.textMuted,
        decoration: TextDecoration.lineThrough,
        fontSize: 13.0.rx(isDesktop),
      ),
      listBullet: TextStyle(
        color: AppColors.primaryLight,
        fontSize: 13.0.rx(isDesktop),
      ),
      strong: TextStyle(
        color: AppColors.textPrimary,
        fontWeight: FontWeight.w700,
        fontSize: 13.0.rx(isDesktop),
      ),
      code: TextStyle(
        color: AppColors.primaryLight,
        backgroundColor: Colors.white.withAlpha(14),
        fontFamily: 'monospace',
        fontSize: 12.0.rx(isDesktop),
      ),
      codeblockPadding: const EdgeInsets.all(10),
      codeblockDecoration: BoxDecoration(
        color: Colors.black.withAlpha(70),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.white.withAlpha(12)),
      ),
      blockquote: TextStyle(
        color: AppColors.textSecondary,
        fontSize: 13.0.rx(isDesktop),
        fontStyle: FontStyle.italic,
      ),
      blockquotePadding: const EdgeInsets.symmetric(
        horizontal: 12,
        vertical: 8,
      ),
      blockquoteDecoration: BoxDecoration(
        color: AppColors.primary.withAlpha(12),
        border: const Border(
          left: BorderSide(color: AppColors.primaryLight, width: 3),
        ),
      ),
      h1: TextStyle(
        color: AppColors.textPrimary,
        fontWeight: FontWeight.bold,
        fontSize: 18.0.rx(isDesktop),
      ),
      h2: TextStyle(
        color: AppColors.textPrimary,
        fontWeight: FontWeight.bold,
        fontSize: 16.0.rx(isDesktop),
      ),
      h3: TextStyle(
        color: AppColors.textPrimary,
        fontWeight: FontWeight.bold,
        fontSize: 14.0.rx(isDesktop),
      ),
      h4: TextStyle(
        color: AppColors.textPrimary,
        fontWeight: FontWeight.w600,
        fontSize: 13.5.rx(isDesktop),
      ),
      h5: TextStyle(
        color: AppColors.textPrimary,
        fontWeight: FontWeight.w600,
        fontSize: 13.0.rx(isDesktop),
      ),
      h6: TextStyle(
        color: AppColors.textSecondary,
        fontWeight: FontWeight.w600,
        fontSize: 12.5.rx(isDesktop),
      ),
      tableHead: TextStyle(
        color: AppColors.textPrimary,
        fontWeight: FontWeight.w700,
        fontSize: 12.5.rx(isDesktop),
      ),
      tableBody: TextStyle(
        color: AppColors.textSecondary,
        fontSize: 12.5.rx(isDesktop),
      ),
      tableBorder: TableBorder.all(color: Colors.white.withAlpha(20)),
      checkbox: const TextStyle(color: AppColors.primaryLight),
      horizontalRuleDecoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: Colors.white.withAlpha(20), width: 1),
        ),
      ),
    );
  }
}

class _UpdateActionFooter extends StatelessWidget {
  final UpdateDownloadSnapshot state;
  final bool isDesktop;
  final VoidCallback onStartDownload;
  final VoidCallback onCancelDownload;
  final VoidCallback onLaunchWebsiteFallback;

  const _UpdateActionFooter({
    required this.state,
    required this.isDesktop,
    required this.onStartDownload,
    required this.onCancelDownload,
    required this.onLaunchWebsiteFallback,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (state.errorMessage.isNotEmpty) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppColors.danger.withAlpha(15),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: AppColors.danger.withAlpha(30)),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.error_outline_rounded,
                  color: AppColors.danger,
                  size: 18.rx(isDesktop),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    state.errorMessage,
                    style: TextStyle(
                      color: AppColors.danger,
                      fontSize: 12.0.rx(isDesktop),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(height: 16.0.rh(isDesktop)),
        ],
        if (state.isDownloading)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      state.status,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12.rx(isDesktop),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${(state.progress * 100).toStringAsFixed(0)}%',
                    style: TextStyle(
                      color: AppColors.primaryLight,
                      fontSize: 12.rx(isDesktop),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              SizedBox(height: 8.rh(isDesktop)),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: state.progress > 0 ? state.progress : null,
                  minHeight: 6.rh(isDesktop),
                  backgroundColor: AppColors.primary.withAlpha(20),
                  valueColor: const AlwaysStoppedAnimation<Color>(
                    AppColors.primary,
                  ),
                ),
              ),
              SizedBox(height: 10.rh(isDesktop)),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: onCancelDownload,
                  child: Text(
                    'Cancel',
                    style: TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 13.rx(isDesktop),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          )
        else
          _buildIdleActions(context),
      ],
    );
  }

  Widget _buildIdleActions(BuildContext context) {
    final Widget laterButton = TextButton(
      onPressed: () => Navigator.of(context).pop(),
      style: TextButton.styleFrom(
        padding: EdgeInsets.symmetric(
          horizontal: isDesktop ? 16.rw(isDesktop) : 0,
          vertical: 10.rh(isDesktop),
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10.rr(isDesktop)),
        ),
      ),
      child: Text(
        'Later',
        style: TextStyle(
          color: AppColors.textMuted,
          fontSize: 13.0.rx(isDesktop),
          fontWeight: FontWeight.w600,
        ),
      ),
    );

    final Widget primaryLabel = Text(
      state.errorMessage.isNotEmpty ? 'Retry' : 'Update Now',
      style: TextStyle(
        color: Colors.white,
        fontWeight: FontWeight.w700,
        fontSize: 13.0.rx(isDesktop),
      ),
    );

    final Widget updateButton = Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(10.rr(isDesktop)),
        onTap: onStartDownload,
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: isDesktop ? 20.rw(isDesktop) : 0,
            vertical: 10.rh(isDesktop),
          ),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [AppColors.primary, AppColors.primaryLight],
            ),
            borderRadius: BorderRadius.circular(10.rr(isDesktop)),
            boxShadow: [
              BoxShadow(
                color: AppColors.primary.withAlpha(60),
                blurRadius: 10,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: isDesktop ? primaryLabel : Center(child: primaryLabel),
        ),
      ),
    );

    return Column(
      crossAxisAlignment:
          isDesktop ? CrossAxisAlignment.end : CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment:
              isDesktop ? MainAxisAlignment.end : MainAxisAlignment.start,
          children: isDesktop
              ? [laterButton, SizedBox(width: 12.rw(isDesktop)), updateButton]
              : [
                  Expanded(child: laterButton),
                  SizedBox(width: 12.rw(isDesktop)),
                  Expanded(flex: 2, child: updateButton),
                ],
        ),
        if (state.errorMessage.isNotEmpty) ...[
          SizedBox(height: 12.rh(isDesktop)),
          TextButton.icon(
            onPressed: onLaunchWebsiteFallback,
            icon: Icon(
              Icons.open_in_browser,
              size: 16.rx(isDesktop),
              color: AppColors.primaryLight,
            ),
            label: Text(
              'Download from Website',
              style: TextStyle(
                color: AppColors.primaryLight,
                fontSize: 13.rx(isDesktop),
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ],
    );
  }
}
