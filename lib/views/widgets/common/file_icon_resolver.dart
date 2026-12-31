import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// Maps file names and extensions to visual Material icons for presentation
/// lists (history entries, queued transfer items, and folder indicators).
class FileIconResolver {
  FileIconResolver._();

  static IconData iconForFileName(String fileName) {
    final ext = p.extension(fileName).toLowerCase();
    switch (ext) {
      case '.jpg':
      case '.jpeg':
      case '.png':
      case '.gif':
      case '.webp':
      case '.heic':
        return Icons.photo_library_rounded;
      case '.mp4':
      case '.mkv':
      case '.avi':
      case '.mov':
      case '.webm':
        return Icons.smart_display_rounded;
      case '.mp3':
      case '.wav':
      case '.m4a':
      case '.flac':
      case '.ogg':
        return Icons.headphones_rounded;
      case '.pdf':
        return Icons.picture_as_pdf_rounded;
      case '.doc':
      case '.docx':
      case '.txt':
      case '.rtf':
      case '.md':
        return Icons.notes_rounded;
      case '.zip':
      case '.rar':
      case '.7z':
      case '.tar':
      case '.gz':
        return Icons.archive_rounded;
      case '.apk':
        return Icons.android_rounded;
      case '.exe':
      case '.msi':
        return Icons.terminal_rounded;
      default:
        if (ext.isEmpty) return Icons.folder_copy_rounded;
        return Icons.insert_drive_file_rounded;
    }
  }
}
