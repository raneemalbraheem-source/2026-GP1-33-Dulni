import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;

/// Why a route request did not produce a route.
enum OrsFailureKind {
  none,
  notConfigured,
  network,
  timeout,
  endpointUnavailable,
  auth,
  quota,
  noRoute,
  invalidResponse,
  server,
}

class PedestrianRouteResult {
  final List<LatLng> points;
  final double distanceMeters;

  /// Walking time reported by ORS (0 when the response had no summary).
  final double durationSeconds;

  final OrsFailureKind failure;

  /// Developer-only detail. Never shown to the user.
  final String? debugMessage;

  const PedestrianRouteResult({
    required this.points,
    required this.distanceMeters,
    this.durationSeconds = 0,
    this.failure = OrsFailureKind.none,
    this.debugMessage,
  });

  const PedestrianRouteResult.failure(
    OrsFailureKind failure, [
    String? debugMessage,
  ]) : this(
          points: const [],
          distanceMeters: 0,
          failure: failure,
          debugMessage: debugMessage,
        );

  bool get isEmpty => points.isEmpty;
  bool get isSuccess => failure == OrsFailureKind.none && points.isNotEmpty;

  /// Arabic message that is safe to show or speak to the user.
  String get userMessage {
    switch (failure) {
      case OrsFailureKind.none:
        return '';
      case OrsFailureKind.notConfigured:
        return 'مفتاح خدمة المسارات غير مُعدّ في التطبيق.';
      case OrsFailureKind.network:
        return 'تعذر الاتصال بخدمة المسارات. تحقق من الإنترنت وحاول مجددًا.';
      case OrsFailureKind.timeout:
        return 'استغرقت خدمة المسارات وقتًا طويلًا. حاول مجددًا.';
      case OrsFailureKind.endpointUnavailable:
        return 'خدمة المسارات غير متاحة حاليًا. حاول لاحقًا.';
      case OrsFailureKind.auth:
        return 'مفتاح خدمة المسارات غير صالح أو غير مصرّح له.';
      case OrsFailureKind.quota:
        return 'تم تجاوز حد استخدام خدمة المسارات. حاول بعد قليل.';
      case OrsFailureKind.noRoute:
        return 'لا يتوفر مسار مشاة بين هاتين النقطتين. جرّب نقطة بداية أو وجهة أخرى.';
      case OrsFailureKind.invalidResponse:
        return 'وصل رد غير متوقع من خدمة المسارات. حاول مجددًا.';
      case OrsFailureKind.server:
        return 'خدمة المسارات تواجه مشكلة مؤقتة. حاول لاحقًا.';
    }
  }
}

class ORSService {
  // openrouteservice moved from api.openrouteservice.org (removed on
  // 2026-11-24) to api.heigit.org. Override with --dart-define=ORS_BASE_URL=...
  static const String _baseUrl = String.fromEnvironment(
    'ORS_BASE_URL',
    defaultValue: 'https://api.heigit.org/openrouteservice',
  );

  // The key is NOT stored in the source code. Run the app with:
  //   flutter run --dart-define-from-file=dart_defines.json
  static const String _apiKey = String.fromEnvironment('ORS_API_KEY');

  static const String _profile = 'foot-walking';
  static const Duration _timeout = Duration(seconds: 20);

  Uri get _uri {
    final base = _baseUrl.replaceAll(RegExp(r'/+$'), '');
    return Uri.parse('$base/v2/directions/$_profile/geojson');
  }

  void _log(String message) {
    if (kDebugMode) debugPrint('ORS $message');
  }

  String _snippet(String body) {
    final flat = body.replaceAll(RegExp(r'\s+'), ' ').trim();
    return flat.length <= 200 ? flat : '${flat.substring(0, 200)}...';
  }

  String _errorDetail(Object? decoded) {
    if (decoded is Map) {
      final error = decoded['error'];
      if (error is Map) {
        return 'code ${error['code']}: ${error['message']}';
      }
      if (error != null) return error.toString();
    }
    return _snippet(jsonEncode(decoded));
  }

  Future<PedestrianRouteResult> getPedestrianRouteWithDistance(
    LatLng start,
    LatLng destination,
  ) async {
    if (_apiKey.trim().isEmpty) {
      _log(
        'ORS_API_KEY is empty. Run with '
        '--dart-define-from-file=dart_defines.json (full restart, not hot reload).',
      );
      return const PedestrianRouteResult.failure(
        OrsFailureKind.notConfigured,
      );
    }

    final uri = _uri;
    _log(
      'Request -> ${uri.host}${uri.path} '
      'start:(${start.latitude}, ${start.longitude}) '
      'dest:(${destination.latitude}, ${destination.longitude})',
    );

    http.Response response;
    try {
      response = await http
          .post(
            uri,
            headers: {
              'Authorization': _apiKey,
              'Content-Type': 'application/json',
              'Accept': 'application/json, application/geo+json',
            },
            body: jsonEncode({
              'coordinates': [
                [start.longitude, start.latitude],
                [destination.longitude, destination.latitude],
              ],
            }),
          )
          .timeout(_timeout);
    } on TimeoutException {
      _log('Request timed out after ${_timeout.inSeconds}s');
      return const PedestrianRouteResult.failure(OrsFailureKind.timeout);
    } catch (error) {
      _log('Network error: ${error.runtimeType}');
      return PedestrianRouteResult.failure(
        OrsFailureKind.network,
        error.runtimeType.toString(),
      );
    }

    final contentType = (response.headers['content-type'] ?? '').toLowerCase();
    _log(
      'Response <- HTTP ${response.statusCode}, '
      'content-type: ${contentType.isEmpty ? '(none)' : contentType}',
    );

    if (response.statusCode == 429) {
      return const PedestrianRouteResult.failure(OrsFailureKind.quota);
    }

    // An HTML page (removed host, proxy error, captive portal) must never be
    // parsed as a route or mistaken for "no route found".
    if (!contentType.contains('json')) {
      final snippet = _snippet(utf8.decode(
        response.bodyBytes,
        allowMalformed: true,
      ));
      _log('Non-JSON response. Body starts with: $snippet');
      return PedestrianRouteResult.failure(
        OrsFailureKind.endpointUnavailable,
        'HTTP ${response.statusCode}, $contentType',
      );
    }

    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException catch (error) {
      _log('Invalid JSON: ${error.message}');
      return PedestrianRouteResult.failure(
        OrsFailureKind.invalidResponse,
        error.message,
      );
    }

    if (response.statusCode != 200) {
      final detail = _errorDetail(decoded);
      _log('HTTP ${response.statusCode}: $detail');
      final status = response.statusCode;
      if (status == 401 || status == 403) {
        return PedestrianRouteResult.failure(OrsFailureKind.auth, detail);
      }
      if (status == 400 || status == 404) {
        // e.g. 2010 "could not find routable point", 2004 distance limit.
        return PedestrianRouteResult.failure(OrsFailureKind.noRoute, detail);
      }
      if (status >= 500) {
        return PedestrianRouteResult.failure(OrsFailureKind.server, detail);
      }
      return PedestrianRouteResult.failure(
        OrsFailureKind.invalidResponse,
        detail,
      );
    }

    if (decoded is! Map) {
      return const PedestrianRouteResult.failure(
        OrsFailureKind.invalidResponse,
        'Top-level JSON is not an object.',
      );
    }

    final features = decoded['features'];
    if (features is! List || features.isEmpty || features.first is! Map) {
      _log('No features in the response.');
      return const PedestrianRouteResult.failure(
        OrsFailureKind.noRoute,
        'Empty features list.',
      );
    }

    final feature = Map<String, dynamic>.from(features.first as Map);
    final geometry = feature['geometry'];
    final coordinates = geometry is Map ? geometry['coordinates'] : null;
    if (coordinates is! List || coordinates.isEmpty) {
      _log('No coordinates in the first feature.');
      return const PedestrianRouteResult.failure(
        OrsFailureKind.noRoute,
        'Empty coordinates list.',
      );
    }

    // GeoJSON order is [longitude, latitude, (elevation)].
    final points = <LatLng>[];
    for (final coordinate in coordinates) {
      if (coordinate is List &&
          coordinate.length >= 2 &&
          coordinate[0] is num &&
          coordinate[1] is num) {
        points.add(
          LatLng(
            (coordinate[1] as num).toDouble(),
            (coordinate[0] as num).toDouble(),
          ),
        );
      }
    }
    if (points.isEmpty) {
      return const PedestrianRouteResult.failure(
        OrsFailureKind.invalidResponse,
        'No valid coordinate pairs.',
      );
    }

    final properties = feature['properties'];
    final summary = properties is Map ? properties['summary'] : null;
    final distanceMeters =
        summary is Map ? ((summary['distance'] as num?) ?? 0).toDouble() : 0.0;
    final durationSeconds =
        summary is Map ? ((summary['duration'] as num?) ?? 0).toDouble() : 0.0;

    _log(
      'Success -> points: ${points.length}, '
      'distance: ${distanceMeters.toStringAsFixed(1)} m, '
      'duration: ${durationSeconds.toStringAsFixed(0)} s',
    );

    return PedestrianRouteResult(
      points: points,
      distanceMeters: distanceMeters,
      durationSeconds: durationSeconds,
    );
  }

  Future<List<LatLng>> getPedestrianRoute(
    LatLng start,
    LatLng destination,
  ) async {
    final result = await getPedestrianRouteWithDistance(start, destination);
    return result.points;
  }
}