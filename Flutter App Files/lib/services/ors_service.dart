import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:google_maps_flutter/google_maps_flutter.dart';

class ORSService {
  static const String _endpoint =
      'https://api.openrouteservice.org/v2/directions/foot-walking/geojson';

  final String _apiKey =
      'eyJvcmciOiI1YjNjZTM1OTc4NTExMTAwMDFjZjYyNDgiLCJpZCI6IjQyMTdlNjIwZjc3YzRmN2U5ZTc5YjJlNWZjMGExNDA4IiwiaCI6Im11cm11cjY0In0=';

  Future<List<LatLng>> getPedestrianRoute(
    LatLng start,
    LatLng destination,
  ) async {
    try {
      debugPrint(
        'ORS Request -> start: (${start.latitude}, ${start.longitude}), '
        'dest: (${destination.latitude}, ${destination.longitude})',
      );
debugPrint('ORS Endpoint: $_endpoint');
debugPrint('ORS API Key: $_apiKey');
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
debugPrint('STATUS: ${response.statusCode}');
debugPrint('BODY: ${response.body}');
      if (response.statusCode != 200) {
        debugPrint('ORS Error ${response.statusCode}: ${response.body}');
        return [];
      }

      final Map<String, dynamic> data =
          jsonDecode(response.body) as Map<String, dynamic>;
      final List<dynamic>? features = data['features'] as List<dynamic>?;

      if (features == null || features.isEmpty) {
        debugPrint('ORS Warning: empty features list');
        return [];
      }

      final Map<String, dynamic>? geometry =
          features.first['geometry'] as Map<String, dynamic>?;
      final List<dynamic>? coordinates =
          geometry?['coordinates'] as List<dynamic>?;

      if (coordinates == null || coordinates.isEmpty) {
        debugPrint('ORS Warning: empty coordinates list');
        return [];
      }

      return coordinates.map<LatLng>((coord) {
        final List<dynamic> point = coord as List<dynamic>;
        return LatLng(
          (point[1] as num).toDouble(),
          (point[0] as num).toDouble(),
        );
      }).toList();
    } catch (e) {
      debugPrint('ORS Exception: $e');
      return [];
    }
  }
}