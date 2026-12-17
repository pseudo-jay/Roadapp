import 'package:flutter/foundation.dart';

import '../models/report.dart';
import 'report_store.dart';

/// Where hazard-ahead alerts get crowd reports from.
///
/// The prototype reads the on-device [ReportStore]. A shared backend
/// (e.g. Supabase + PostGIS) implements the same interface: [nearby] becomes
/// a radius query (or a Realtime subscription per map tile) and
/// [recordPassing] writes the driver's yes/no answer.
abstract class HazardFeed implements Listenable {
  /// Submitted reports around a point. Filtering for "active" and "ahead"
  /// happens in HazardAlertEngine, so a backend may over-fetch.
  Iterable<Report> nearby(double lat, double lng, {double radiusMeters});

  Future<void> recordPassing(Report r, {required bool stillThere});
}

class LocalHazardFeed extends ChangeNotifier implements HazardFeed {
  LocalHazardFeed(this._store) {
    _store.addListener(notifyListeners);
  }

  final ReportStore _store;

  @override
  Iterable<Report> nearby(
    double lat,
    double lng, {
    double radiusMeters = 5000,
  }) => _store.all.where((r) => !r.isDraft);

  @override
  Future<void> recordPassing(Report r, {required bool stillThere}) =>
      _store.recordPassing(r, stillThere: stillThere);

  @override
  void dispose() {
    _store.removeListener(notifyListeners);
    super.dispose();
  }
}
