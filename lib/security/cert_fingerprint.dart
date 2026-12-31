import 'dart:io';

import 'package:crypto/crypto.dart';

/// Pure-Dart X.509 DER SHA-256 certificate fingerprint helpers (zero Flutter or
/// `path_provider` dependencies so background transfer isolates remain strictly
/// free of UI/MethodChannel bindings).
String fingerprintFromDerBytes(List<int> derBytes) {
  return sha256.convert(derBytes).toString().toLowerCase();
}

/// Computes the lowercase SHA-256 hex digest of an [X509Certificate]'s DER
/// encoding.
String fingerprintFromCertificate(X509Certificate cert) {
  return fingerprintFromDerBytes(cert.der);
}
