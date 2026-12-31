/// Negative-cache TTL tracker preventing repeated failed 5GHz Direct SoftAP
/// host startups on either the local adapter or a remote peer.
class DirectHostCooldownTracker {
  final Map<String, DateTime> _peersLacking5gHostUntil = <String, DateTime>{};
  DateTime? _local5gHostSuppressUntil;
  bool nativeCanHostDirect5g = false;

  bool isPeerLacking5gHost(String peerId) {
    final key = peerId.trim().toLowerCase();
    final expiry = _peersLacking5gHostUntil[key];
    if (expiry == null) return false;
    if (DateTime.now().isAfter(expiry)) {
      _peersLacking5gHostUntil.remove(key);
      return false;
    }
    return true;
  }

  void markPeerLacking5gHost(String peerId, {required bool isUnsupported}) {
    final now = DateTime.now();
    _peersLacking5gHostUntil.removeWhere((_, exp) => now.isAfter(exp));
    final ttl = isUnsupported
        ? const Duration(minutes: 5)
        : const Duration(seconds: 60);
    _peersLacking5gHostUntil[peerId.trim().toLowerCase()] = now.add(ttl);
  }

  void suppressLocal5gHost({Duration duration = const Duration(minutes: 5)}) {
    _local5gHostSuppressUntil = DateTime.now().add(duration);
  }

  void resetNativeCapability(bool canHost5g) {
    nativeCanHostDirect5g = canHost5g;
    _local5gHostSuppressUntil = null;
  }

  /// Returns `true` when an earlier local 5GHz suppression TTL has expired and
  /// [nativeCanHostDirect5g] can now be restored.
  bool consumeExpiredLocalSuppression() {
    final suppressUntil = _local5gHostSuppressUntil;
    if (suppressUntil != null && DateTime.now().isAfter(suppressUntil)) {
      _local5gHostSuppressUntil = null;
      return nativeCanHostDirect5g;
    }
    return false;
  }
}
