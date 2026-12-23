import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// Transport only. Reachability and upload success still come from the API.
String analyticsTransport(List<ConnectivityResult> links) {
  if (links.contains(ConnectivityResult.wifi)) return 'wifi';
  if (links.contains(ConnectivityResult.mobile)) return 'cellular';
  if (links.length == 1 && links.single == ConnectivityResult.none) {
    return 'offline';
  }
  return 'none';
}

class AnalyticsEnvironment {
  String version = 'unknown';
  String build = 'unknown';
  String network = 'none';
  StreamSubscription<List<ConnectivityResult>>? _subscription;
  int _revision = 0;

  Future<void> initialize() async {
    await Future.wait([_loadVersion(), _observeNetwork()]);
  }

  Future<void> _loadVersion() async {
    try {
      final info = await PackageInfo.fromPlatform().timeout(
        const Duration(seconds: 2),
      );
      if (info.version.isNotEmpty) version = info.version;
      if (info.buildNumber.isNotEmpty) build = info.buildNumber;
    } on Object {
      // Diagnostics should never block launch.
    }
  }

  Future<void> _observeNetwork() async {
    try {
      final connectivity = Connectivity();
      final initial = _revision;
      _subscription = connectivity.onConnectivityChanged.listen(
        (links) {
          _revision++;
          network = analyticsTransport(links);
        },
        onError: (Object _) {
          _revision++;
          network = 'none';
        },
      );
      final links = await connectivity.checkConnectivity().timeout(
        const Duration(seconds: 2),
      );
      if (_revision == initial) network = analyticsTransport(links);
    } on Object {
      // Keep the last stream event or the unknown value.
    }
  }

  void dispose() {
    _revision++;
    unawaited(_subscription?.cancel());
  }
}
