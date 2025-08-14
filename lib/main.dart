import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:fluttertoast/fluttertoast.dart';
import 'package:http/http.dart' as http;
import 'dart:ui' as ui;

void main() {
  runApp(const OSMRouteApp());
}

class OSMRouteApp extends StatelessWidget {
  const OSMRouteApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Courier → Destination',
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: const RouteScreen(),
      debugShowCheckedModeBanner: false,
    );
  }
}

class RouteScreen extends StatefulWidget {
  const RouteScreen({super.key});
  @override
  State<RouteScreen> createState() => _RouteScreenState();
}

class _RouteScreenState extends State<RouteScreen> with TickerProviderStateMixin {
  final MapController _mapController = MapController();

  // შეცვალე დანიშნულება საჭირო კოორდინატებით
  static const LatLng destination = LatLng(41.7088, 44.8766);
  static const double arriveThresholdM = 20.0;
  static const double offRouteThresholdM = 25.0;

  // პოზიციები
  LatLng? _gpsLatLng;                         // პლანშეტის მიმდინარე GPS
  LatLng? _carLatLng, _fromLatLng, _toLatLng; // ანიმაციური მანქანა
  double _bearingRad = 0.0;

  // აქტიური საგზაო მარშრუტი OSRM-იდან (სრული), ვჭრით "დარჩენილზე"
  List<LatLng> _routePolyline = [];

  // კონტროლი
  bool _isRouting = false;
  LatLng? _lastRouteFrom;
  Timer? _timer;
  bool _arrived = false;
  String _status = 'ველოდები ლოკაციას…';

  // ანიმაციები
  late final AnimationController _animCtrl;
  late final Animation<double> _anim;
  late final AnimationController _pulseCtrl;
  late final Animation<double> _pulse;

  @override
  void initState() {
    super.initState();

    // მანქანის გლუვი მოძრაობა
    _animCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 4800));
    _anim = CurvedAnimation(parent: _animCtrl, curve: Curves.easeInOut)
      ..addListener(() {
        if (_fromLatLng == null || _toLatLng == null) return;
        final t = _anim.value;
        _carLatLng = LatLng(
          _fromLatLng!.latitude + (_toLatLng!.latitude - _fromLatLng!.latitude) * t,
          _fromLatLng!.longitude + (_toLatLng!.longitude - _fromLatLng!.longitude) * t,
        );
        setState(() {});
      });

    // დანიშნულების "კაცუნას" პულსაცია
    _pulseCtrl = AnimationController(vsync: this, duration: const Duration(seconds: 2))
      ..repeat(reverse: true);
    _pulse = CurvedAnimation(parent: _pulseCtrl, curve: Curves.easeInOut);

    _initLocation();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _animCtrl.dispose();
    _pulseCtrl.dispose();
    super.dispose();
  }

  // ===== Robust GPS start =====
  Future<void> _initLocation() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      setState(() => _status = 'Location is OFF. ჩართე GPS → Settings.');
      await Geolocator.openLocationSettings();
      await Future.delayed(const Duration(seconds: 2));
      if (!await Geolocator.isLocationServiceEnabled()) return;
    }
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied) {
        setState(() => _status = 'Location permission denied');
        return;
      }
    }
    if (permission == LocationPermission.deniedForever) {
      setState(() => _status = 'Permission permanently denied — გახსენით Settings.');
      await Geolocator.openAppSettings();
      return;
    }

    // 1) Last known — UI სწრაფად ამუშავდეს
    try {
      final last = await Geolocator.getLastKnownPosition();
      if (last != null) {
        _applyNewGps(LatLng(last.latitude, last.longitude), animateMap: true);
      }
    } catch (_) {}

    // 2) Current with timeout (+ stream fallback)
    Position? firstFix;
    try {
      firstFix = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.best,
        timeLimit: const Duration(seconds: 10),
      );
    } on TimeoutException {
      try {
        firstFix = await Geolocator.getPositionStream(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 0,
          ),
        ).first.timeout(const Duration(seconds: 15));
      } catch (_) {}
    } catch (_) {}

    if (firstFix != null) {
      _applyNewGps(LatLng(firstFix.latitude, firstFix.longitude),
          animateMap: _gpsLatLng == null);
    } else if (_gpsLatLng == null) {
      setState(() => _status =
      'ვერ მივიღე GPS ფიქსი. გადი ღია სივრცეში/ჩართე GPS და სცადე Refresh.');
    }

    // პერიოდული განახლება + reroute (5 წმ)
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) async {
      if (_arrived) return;
      try {
        final p = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.best,
          timeLimit: const Duration(seconds: 8),
        );
        _applyNewGps(LatLng(p.latitude, p.longitude));
        _triggerReroute(); // ნორმალური რეჟიმის რერუტი
      } catch (_) {}
    });

    if (_gpsLatLng != null) _triggerReroute(force: true); // საწყისი როუტი
  }

  // Retry ღილაკი (სურვილისამებრ)
  Future<void> _retryGpsNow() async {
    setState(() => _status = 'ვცდილობ GPS ფიქსს…');
    try {
      final p = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.best,
        timeLimit: const Duration(seconds: 10),
      );
      _applyNewGps(LatLng(p.latitude, p.longitude), animateMap: _gpsLatLng == null);
      _triggerReroute(force: true);
    } catch (_) {
      try {
        final s = await Geolocator.getPositionStream(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 0,
          ),
        ).first.timeout(const Duration(seconds: 15));
        _applyNewGps(LatLng(s.latitude, s.longitude), animateMap: _gpsLatLng == null);
        _triggerReroute(force: true);
      } catch (_) {
        setState(() => _status = 'GPS მაინც ვერ მივიღე. გადაამოწმე ჩართვა/ნებართვა.');
      }
    }
  }

  // ===== Apply GPS, animate, detect off-route =====
  void _applyNewGps(LatLng newPos, {bool animateMap = false}) {
    _gpsLatLng = newPos;
    debugPrint('COURIER GPS → lat=${newPos.latitude}, lon=${newPos.longitude}');

    if (_carLatLng == null) {
      _carLatLng = newPos;
      _fromLatLng = newPos;
      _toLatLng = newPos;
    } else {
      _fromLatLng = _carLatLng;
      _toLatLng = newPos;
      _bearingRad = _bearingRadians(_fromLatLng!, _toLatLng!);
      _animCtrl
        ..stop()
        ..reset()
        ..forward();
    }

    if (animateMap) _mapController.move(newPos, 16);

    // Off-route: თუ არსებული როუტიდან > 25 მ ვართ — დაუყოვნებლივი ალტერნატიული რერუტი
    if (_routePolyline.length >= 2) {
      final dToRoute = _distanceToPolylineMeters(newPos, _routePolyline);
      if (dToRoute > offRouteThresholdM) {
        Fluttertoast.showToast(msg: 'გზას აცდი — ვანგარიშებ ალტერნატიულ მარშრუტს...');
        _triggerReroute(force: true);
      }
    }

    _evaluateArrival(newPos);
    setState(() {});
  }

  // ===== Routing: always from current GPS; alternatives+shortest =====
  Future<void> _triggerReroute({bool force = false}) async {
    if (_isRouting || _gpsLatLng == null || _arrived) return;

    final movedEnough = _lastRouteFrom == null
        ? true
        : _haversineMeters(_lastRouteFrom!, _gpsLatLng!) > 6.0;

    if (!force && !movedEnough) return;

    _isRouting = true;
    final from = _gpsLatLng!;
    try {
      final uri = Uri.parse(
        'https://router.project-osrm.org/route/v1/driving/'
            '${from.longitude},${from.latitude};'
            '${destination.longitude},${destination.latitude}'
            '?overview=full&geometries=geojson&alternatives=true&steps=false',
      );

      final res = await http.get(uri, headers: {'User-Agent': 'com.example.tracking_app'});
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final routes = (data['routes'] as List?) ?? [];
        if (routes.isNotEmpty) {
          // ავიღოთ ყველაზე მოკლე დისტანციის მქონე ალტერნატივა
          Map<String, dynamic> best = routes.first as Map<String, dynamic>;
          for (final r in routes.skip(1)) {
            if ((r['distance'] as num).toDouble() < (best['distance'] as num).toDouble()) {
              best = r as Map<String, dynamic>;
            }
          }
          final geometry = best['geometry'] as Map<String, dynamic>;
          final coords = (geometry['coordinates'] as List)
              .map((p) => LatLng((p[1] as num).toDouble(), (p[0] as num).toDouble()))
              .toList();

          setState(() {
            _routePolyline = coords; // ძველი როუტი სრულად იცვლება
            _lastRouteFrom = from;
          });
        } else {
          setState(() {
            _routePolyline = [from, destination]; // ფოლბექი
            _lastRouteFrom = from;
          });
        }
      } else {
        setState(() {
          _routePolyline = [from, destination];
          _lastRouteFrom = from;
        });
      }
    } catch (_) {
      setState(() {
        _routePolyline = [from, destination];
        _lastRouteFrom = from;
      });
    } finally {
      _isRouting = false;
    }
  }

  // ===== Arrival & Status =====
  void _evaluateArrival(LatLng me) {
    if (_arrived) return;
    final toDestM = _haversineMeters(me, destination);
    if (toDestM <= arriveThresholdM) {
      _arrived = true;
      _timer?.cancel();
      setState(() {
        _routePolyline = []; // მისვლისას წითელი ხაზი ქრება
      });
      _setStatus('მიზანი მიღწეულია ✅');
      Fluttertoast.showToast(msg: 'უკვე დანიშნულების ადგილზე ხართ ✅');
      HapticFeedback.lightImpact();
      return;
    }
    _setStatus('დანიშნულებამდე: ${_fmtDistance(toDestM)}');
  }

  void _setStatus(String s) {
    if (_status == s) return;
    setState(() => _status = s);
  }

  // ===== Geometry utils =====
  double _haversineMeters(LatLng a, LatLng b) {
    const R = 6371000.0;
    final dLat = _deg2rad(b.latitude - a.latitude);
    final dLon = _deg2rad(b.longitude - a.longitude);
    final lat1 = _deg2rad(a.latitude);
    final lat2 = _deg2rad(b.latitude);
    final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) * math.cos(lat2) * math.sin(dLon / 2) * math.sin(dLon / 2);
    final c = 2 * math.atan2(math.sqrt(h), math.sqrt(1 - h));
    return R * c;
  }

  double _deg2rad(double d) => d * math.pi / 180.0;

  String _fmtDistance(double meters) {
    if (meters >= 1000) {
      final km = meters / 1000.0;
      return '${km.toStringAsFixed(km >= 10 ? 0 : 2)} კმ';
    } else {
      return '${meters.toStringAsFixed(meters >= 100 ? 0 : 1)} მ';
    }
  }

  // კურსი (რადიანებში) a→b
  double _bearingRadians(LatLng a, LatLng b) {
    final lat1 = _deg2rad(a.latitude);
    final lat2 = _deg2rad(b.latitude);
    final dLon = _deg2rad(b.longitude - a.longitude);
    final y = math.sin(dLon) * math.cos(lat2);
    final x = math.cos(lat1) * math.sin(lat2) -
        math.sin(lat1) * math.cos(lat2) * math.cos(dLon);
    return math.atan2(y, x);
  }

  // Plane approx — მანძილი პოლილაინამდე
  double _distanceToPolylineMeters(LatLng p, List<LatLng> poly) {
    if (poly.length < 2) return double.infinity;
    double minD = double.infinity;
    for (int i = 0; i < poly.length - 1; i++) {
      final d = _distancePointToSegmentMeters(p, poly[i], poly[i + 1]);
      if (d < minD) minD = d;
    }
    return minD;
  }

  double _distancePointToSegmentMeters(LatLng p, LatLng a, LatLng b) {
    final lat0 = (a.latitude + b.latitude) / 2.0;
    const mPerDegLat = 111320.0;
    final mPerDegLon = 111320.0 * math.cos(_deg2rad(lat0));

    final ax = a.longitude * mPerDegLon, ay = a.latitude * mPerDegLat;
    final bx = b.longitude * mPerDegLon, by = b.latitude * mPerDegLat;
    final px = p.longitude * mPerDegLon, py = p.latitude * mPerDegLat;

    final vx = bx - ax, vy = by - ay;
    final wx = px - ax, wy = py - ay;

    final c1 = vx * wx + vy * wy;
    if (c1 <= 0) return math.sqrt((px - ax) * (px - ax) + (py - ay) * (py - ay));

    final c2 = vx * vx + vy * vy;
    if (c2 <= c1) return math.sqrt((px - bx) * (px - bx) + (py - by) * (py - by));

    final t = c1 / c2;
    final projx = ax + t * vx, projy = ay + t * vy;
    return math.sqrt((px - projx) * (px - projx) + (py - projy) * (py - projy));
  }

  // დარჩენილი როუტი: პოლილაინის „დაჭრა“ მანქანამდე
  List<LatLng> _remainingRouteFrom(LatLng pos, List<LatLng> route) {
    if (route.length < 2) return [];
    int bestIdx = 0;
    double bestDist = double.infinity;
    LatLng bestProj = route.first;

    for (int i = 0; i < route.length - 1; i++) {
      final res = _projectOnSegment(pos, route[i], route[i + 1]);
      if (res.dist < bestDist) {
        bestDist = res.dist;
        bestIdx = i;
        bestProj = res.point;
      }
    }

    final remaining = <LatLng>[bestProj];
    for (int j = bestIdx + 1; j < route.length; j++) {
      remaining.add(route[j]);
    }
    return remaining;
  }

  // პროექცია სეგმენტზე (plane approx)
  _ProjResult _projectOnSegment(LatLng p, LatLng a, LatLng b) {
    final lat0 = (a.latitude + b.latitude) / 2.0;
    const mPerDegLat = 111320.0;
    final mPerDegLon = 111320.0 * math.cos(_deg2rad(lat0));

    final ax = a.longitude * mPerDegLon, ay = a.latitude * mPerDegLat;
    final bx = b.longitude * mPerDegLon, by = b.latitude * mPerDegLat;
    final px = p.longitude * mPerDegLon, py = p.latitude * mPerDegLat;

    final vx = bx - ax, vy = by - ay;
    final wx = px - ax, wy = py - ay;

    final c1 = vx * wx + vy * wy;
    final c2 = vx * vx + vy * vy;

    double t = (c2 == 0) ? 0 : (c1 / c2);
    if (t < 0) t = 0;
    if (t > 1) t = 1;

    final projx = ax + t * vx, projy = ay + t * vy;
    final dist = math.sqrt((px - projx) * (px - projx) + (py - projy) * (py - projy));

    final projLat = projy / mPerDegLat;
    final projLon = projx / mPerDegLon;
    return _ProjResult(LatLng(projLat, projLon), t, dist);
  }

  // ===== UI =====
  @override
  Widget build(BuildContext context) {
    if (_gpsLatLng == null) {
      return Scaffold(
        appBar: AppBar(
          title: const Text('Courier → Destination'),
          actions: [
            IconButton(
              tooltip: 'Refresh GPS',
              onPressed: _retryGpsNow,
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(),
                SizedBox(height: 12),
                Text('ველოდები GPS პოზიციას…', style: TextStyle(fontSize: 16)),
              ],
            ),
          ),
        ),
      );
    }

    final center = _carLatLng ?? _gpsLatLng!;
    final List<Polyline> lines = [];

    // "დარჩენილი" მარშრუტი (მანქანიდან დანიშნულებამდე)
    List<LatLng> remaining = [];
    if (_routePolyline.length >= 2) {
      remaining = _remainingRouteFrom(center, _routePolyline);
    }

    if (remaining.length >= 2) {
      final dToFirst = _haversineMeters(center, remaining.first);
      final points = <LatLng>[];
      if (dToFirst > 2.0) points.add(center);
      points.addAll(remaining);
      lines.add(Polyline(points: points, strokeWidth: 5, color: Colors.redAccent));
    } else {
      // ფოლბექი — პირდაპირი ხაზი
      lines.add(Polyline(points: [center, destination], strokeWidth: 4, color: Colors.redAccent));
    }

    final coordText =
        '${_gpsLatLng!.latitude.toStringAsFixed(6)}, ${_gpsLatLng!.longitude.toStringAsFixed(6)}';

    return Scaffold(
      appBar: AppBar(
        title: const Text('Courier → Destination'),
        actions: [
          IconButton(
            tooltip: 'ჩემი ლოკაცია',
            onPressed: () {
              if (_carLatLng != null) _mapController.move(_carLatLng!, 16);
            },
            icon: const Icon(Icons.my_location),
          ),
          IconButton(
            tooltip: 'კოორდინატების კოპირება',
            onPressed: _copyCoordsToClipboard,
            icon: const Icon(Icons.copy_all),
          ),
          IconButton(
            tooltip: 'Refresh GPS',
            onPressed: _retryGpsNow,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          // სტატუსის ზოლი + კოორდინატები
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            width: double.infinity,
            color: Colors.black.withOpacity(0.04),
            child: Row(
              children: [
                Expanded(
                  child: Text(_status,
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                ),
                GestureDetector(
                  onTap: _copyCoordsToClipboard,
                  child: Row(
                    children: [
                      const Icon(Icons.location_on_outlined, size: 18),
                      const SizedBox(width: 4),
                      Text(coordText, style: const TextStyle(fontSize: 13)),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: FlutterMap(
              mapController: _mapController,
              options: MapOptions(initialCenter: _gpsLatLng!, initialZoom: 16),
              children: [
                TileLayer(
                  urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                  userAgentPackageName: 'com.example.tracking_app',
                ),
                PolylineLayer(polylines: lines),
                MarkerLayer(markers: [
                  // დანიშნულება — მხოლოდ კაცუნა (პულსაციით)
                  Marker(
                    point: destination,
                    width: 60,
                    height: 60,
                    child: Tooltip(
                      message: 'შემკვეთი — საბოლოო დანიშნულება',
                      child: _customerMarker(),
                    ),
                  ),
                  // კურიერის მანქანა
                  Marker(
                    point: center,
                    width: 48,
                    height: 48,
                    child: _carMarker(_bearingRad),
                  ),
                ]),
              ],
            ),
          ),
          _legend(),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () {
          final dToDest = _haversineMeters(_gpsLatLng!, destination);
          Fluttertoast.showToast(msg: 'დანიშნულებამდე: ${_fmtDistance(dToDest)}');
        },
        label: const Text('დისტანცია'),
        icon: const Icon(Icons.straighten),
      ),
    );
  }

  Future<void> _copyCoordsToClipboard() async {
    if (_gpsLatLng == null) return;
    final text =
        '${_gpsLatLng!.latitude.toStringAsFixed(6)}, ${_gpsLatLng!.longitude.toStringAsFixed(6)}';
    await Clipboard.setData(ClipboardData(text: text));
    Fluttertoast.showToast(msg: 'კოორდინატები დაკოპირდა: $text');
    HapticFeedback.lightImpact();
  }

  // Amazon-სტილის მრგვალი „მანქანა“
// 🧭 ზედახედვიდან დახატული მანქანა — ბრუნავს bearing-ის მიხედვით
// 🚚 ზედხედის სატვირთო — ბრუნავს bearing-ის მიხედვით
// 🚚 ემოჯი-მანქანა (ბრტყელი 2D), ბრუნავს bearing-ის მიხედვით
  Widget _carMarker(double bearingRad) {
    // 🚚 ემოჯი ნაგულისხმევად მარცხნივ "იყურება",
    // რომ ზედა მიმართულებას დაემთხვეს, -90° ვამატებთ.
    final double emojiLeftFacesUp = -math.pi / 2;

    return Transform.rotate(
      angle: bearingRad + emojiLeftFacesUp,
      child: Container(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.white,
          border: Border.all(color: Colors.black.withOpacity(0.08)),
          boxShadow: const [
            BoxShadow(color: Colors.black26, blurRadius: 6, offset: Offset(0, 3)),
          ],
        ),
        padding: const EdgeInsets.all(6),
        child: const Text(
          '🚚',
          style: TextStyle(fontSize: 28), // სურვილისამებრ შეცვალე ზომა
        ),
      ),
    );
  }



  // 💚 შემკვეთის მარკერი — მხოლოდ კაცუნა + პულსაცია
  Widget _customerMarker() {
    return AnimatedBuilder(
      animation: _pulse,
      builder: (context, _) {
        final scale = 0.9 + 0.3 * _pulse.value; // პულსაცია 0.9→1.2
        final bgOpacity =
        (0.4 - 0.3 * _pulse.value).clamp(0.1, 0.4).toDouble(); // withOpacity(double)

        return Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            // პულსაციის რგოლი
            Transform.scale(
              scale: scale,
              child: Container(
                width: 54,
                height: 54,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.green.withOpacity(bgOpacity),
                ),
              ),
            ),
            // ძირითადი წრე + კაცუნა
            Container(
              padding: const EdgeInsets.all(8),
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  colors: [Color(0xFF2ECC71), Color(0xFF27AE60)],
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                ),
                boxShadow: [
                  BoxShadow(color: Colors.black38, blurRadius: 6, offset: Offset(0, 3)),
                ],
              ),
              child: const Icon(Icons.person, size: 26, color: Colors.white),
            ),
          ],
        );
      },
    );
  }

  Widget _legend() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: Colors.black.withOpacity(0.08))),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('ინსტრუქცია', style: TextStyle(fontWeight: FontWeight.w700)),
          SizedBox(height: 6),
          Text('• წითელი ხაზი: დარჩენილი მარშრუტი მანქანიდან დანიშნულებამდე.'),
          Text('• გზას რომ აცდი (>25მ) — ავტომატური ალტერნატიული რერუტი (უმოკლესი).'),
          Text('• დანიშნულებაზე (≤20მ) — წითელი ხაზი ქრება.'),
        ],
      ),
    );
  }
}

// პროექციის შედეგი
class _ProjResult {
  final LatLng point;
  final double t;     // 0..1 სეგმენტზე
  final double dist;  // მეტრებში
  _ProjResult(this.point, this.t, this.dist);
}

