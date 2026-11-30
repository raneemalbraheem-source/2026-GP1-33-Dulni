import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:google_maps_flutter/google_maps_flutter.dart';

class PedestrianRouteResult {
  final List<LatLng> points;
  final double distanceMeters;

  const PedestrianRouteResult({
    required this.points,
    required this.distanceMeters,
  });

  bool get isEmpty => points.isEmpty;
}

class ORSService {
  static const String _endpoint =
      'https://api.openrouteservice.org/v2/directions/foot-walking/geojson';

  final String _apiKey =
      'eyJvcmciOiI1YjNjZTM1OTc4NTExMTAwMDFjZjYyNDgiLCJpZCI6IjUyM2I3NTAwNDMyNDQ0NGZhMzg4MDUxZDMzMDVjMDE4N2VjZmNlZmE1YjBlZjg0NjI4NDJhMmQxIiwiaCI6Im11cm11cjY0In0=';

  Future<PedestrianRouteResult> getPedestrianRouteWithDistance(
    LatLng start,
    LatLng destination,
  ) async {
    try {
      debugPrint(
        'ORS Request -> start: (${start.latitude}, ${start.longitude}), '
        'dest: (${destination.latitude}, ${destination.longitude})',
      );

      final response = await http.post(
        Uri.parse(_endpoint),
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
      );

      debugPrint('ORS STATUS: ${response.statusCode}');

      if (response.statusCode != 200) {
        debugPrint('ORS Error ${response.statusCode}: ${response.body}');
        return const PedestrianRouteResult(points: [], distanceMeters: 0);
      }

      final Map<String, dynamic> data =
          jsonDecode(response.body) as Map<String, dynamic>;
      final List<dynamic>? features = data['features'] as List<dynamic>?;

      if (features == null || features.isEmpty) {
        debugPrint('ORS Warning: empty features list');
        return const PedestrianRouteResult(points: [], distanceMeters: 0);
      }

      final Map<String, dynamic> firstFeature =
          features.first as Map<String, dynamic>;
      final Map<String, dynamic>? geometry =
          firstFeature['geometry'] as Map<String, dynamic>?;
      final List<dynamic>? coordinates =
          geometry?['coordinates'] as List<dynamic>?;

      if (coordinates == null || coordinates.isEmpty) {
        debugPrint('ORS Warning: empty coordinates list');
        return const PedestrianRouteResult(points: [], distanceMeters: 0);
      }

      final Map<String, dynamic>? properties =
          firstFeature['properties'] as Map<String, dynamic>?;
      final Map<String, dynamic>? summary =
          properties?['summary'] as Map<String, dynamic>?;
      final double distanceMeters =
          ((summary?['distance'] as num?) ?? 0).toDouble();

      final List<LatLng> points = coordinates.map<LatLng>((coord) {
        final List<dynamic> point = coord as List<dynamic>;
        return LatLng(
          (point[1] as num).toDouble(),
          (point[0] as num).toDouble(),
        );
      }).toList();

      debugPrint(
        'ORS Success -> points: ${points.length}, distance: ${distanceMeters.toStringAsFixed(1)} m',
      );

      return PedestrianRouteResult(
        points: points,
        distanceMeters: distanceMeters,
      );
    } catch (e) {
      debugPrint('ORS Exception: $e');
      return const PedestrianRouteResult(points: [], distanceMeters: 0);
    }
  }

  Future<List<LatLng>> getPedestrianRoute(
    LatLng start,
    LatLng destination,
  ) async {
    final result = await getPedestrianRouteWithDistance(start, destination);
    return result.points;
  }
}