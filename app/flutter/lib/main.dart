// =============================================================================
//  Aveo OBD2 Scanner - Flutter dashboard
//  Target: Android phone (portrait)
//  Hardware: ESP32 (SoftAP "Aveo_OBD2_Scanner") reading a 2010 Chevrolet Aveo
//            ECU through an ELM327 Bluetooth adapter (K-Line / KWP2000).
//
//  Data source: HTTP GET http://<esp32-ip>/data  (default 192.168.4.1)
//  Packages   : flutter (Material) + http only.
//
//  ANDROID SETUP (see app/flutter/README.md):
//   - android/app/src/main/AndroidManifest.xml
//       <uses-permission android:name="android.permission.INTERNET"/>
//       <application ... android:usesCleartextTraffic="true">
//     (The ESP32 serves plain http://, which Android 9+ blocks by default.)
// =============================================================================

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

// -----------------------------------------------------------------------------
//  Configuration
// -----------------------------------------------------------------------------

/// All tunable constants live here.
class Cfg {
  static const String defaultIp = '192.168.4.1';
  static const String apSsid = 'Aveo_OBD2_Scanner';

  /// How often telemetry is requested.
  static const Duration pollInterval = Duration(milliseconds: 500);

  /// A request that takes longer than this is abandoned, so the UI never waits.
  static const Duration requestTimeout = Duration(milliseconds: 1500);

  /// Consecutive failed polls before the link is declared "Disconnected".
  /// Prevents the badge from flickering when a single packet is dropped.
  static const int maxMissedPolls = 2;

  // Gauge ranges / thresholds (1.4 L Aveo: redline is roughly 6 500 rpm).
  static const double maxRpm = 8000;
  static const double redlineRpm = 6000;
  static const double maxSpeed = 220;
  static const double coolantWarn = 95; // amber above this
  static const double coolantCritical = 100; // red above this
}

/// Colour palette. Pure black background (AMOLED pixels fully off) with
/// dark-gray panels.
class Pal {
  static const Color bg = Color(0xFF000000);
  static const Color panel = Color(0xFF111112);
  static const Color panelBorder = Color(0xFF212124);
  static const Color text = Color(0xFFF2F2F3);
  static const Color textDim = Color(0xFF8C8C92);
  static const Color ice = Color(0xFF5CE1FF); // RPM / primary accent
  static const Color ok = Color(0xFF35D07F);
  static const Color warn = Color(0xFFFFB020);
  static const Color bad = Color(0xFFFF4D4F);
  static const Color demo = Color(0xFFB49BFF);
}

// -----------------------------------------------------------------------------
//  Data model
// -----------------------------------------------------------------------------

/// One telemetry sample as sent by the ESP32:
/// {"connected":true,"rpm":920,"speed":45,"coolant":89,"battery":13.9, ...}
/// Missing sensors arrive as null and are shown as "--".
class ObdData {
  final bool ecuConnected;
  final double? rpm;
  final double? speed;
  final double? coolant;
  final double? battery;

  const ObdData({
    required this.ecuConnected,
    this.rpm,
    this.speed,
    this.coolant,
    this.battery,
  });

  /// Tolerant parser: accepts ints, doubles or numeric strings; null stays null.
  /// Also accepts the Firebase key names (coolant_c, batt_v).
  factory ObdData.fromJson(Map<String, dynamic> json) {
    double? n(dynamic v) {
      if (v is num) return v.toDouble();
      if (v is String) return double.tryParse(v);
      return null;
    }

    return ObdData(
      ecuConnected: json['connected'] == true,
      rpm: n(json['rpm']),
      speed: n(json['speed']),
      coolant: n(json['coolant'] ?? json['coolant_c']),
      battery: n(json['battery'] ?? json['batt_v']),
    );
  }
}

/// What the status badge shows.
enum LinkState { ecuConnected, espOnly, disconnected, demo }

// -----------------------------------------------------------------------------
//  App entry
// -----------------------------------------------------------------------------

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    systemNavigationBarColor: Colors.black,
    systemNavigationBarIconBrightness: Brightness.light,
    systemNavigationBarContrastEnforced: false,
  ));
  runApp(const AveoObdApp());
}

class AveoObdApp extends StatelessWidget {
  const AveoObdApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Aveo OBD2 Scanner',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Pal.bg,
        colorScheme: const ColorScheme.dark(
          primary: Pal.ice,
          surface: Pal.panel,
        ),
        dialogTheme: const DialogThemeData(backgroundColor: Color(0xFF151517)),
      ),
      home: const DashboardPage(),
    );
  }
}

// -----------------------------------------------------------------------------
//  Dashboard page (state, polling, demo simulation)
// -----------------------------------------------------------------------------

class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  // ---- networking ----
  final http.Client _client = http.Client();
  Timer? _timer;
  String _ip = Cfg.defaultIp;
  bool _inFlight = false; // true while a request is pending (no overlap)
  int _failCount = 0;
  int _epoch = 0; // bumped whenever IP / mode changes; stale replies are ignored

  // ---- UI state ----
  bool _demo = false;
  LinkState _link = LinkState.disconnected;
  ObdData? _data;

  // ---- demo simulation state ----
  final math.Random _rng = math.Random();
  double _simClock = 0;
  double _simSpeed = 0;
  double _simTarget = 0;
  double _simTargetTimer = 2;
  double _simRpm = 860;
  double _simCoolant = 72;
  bool _simOverheat = false;

  @override
  void initState() {
    super.initState();
    // One periodic timer drives both real polling and demo simulation.
    _timer = Timer.periodic(Cfg.pollInterval, (_) => _onTick());
    _onTick(); // first sample immediately instead of after 500 ms
  }

  @override
  void dispose() {
    _timer?.cancel();
    _client.close();
    super.dispose();
  }

  void _onTick() {
    if (_demo) {
      _tickDemo();
    } else {
      _pollEsp();
    }
  }

  // ---------------------------------------------------------------------------
  //  Real telemetry: HTTP GET http://<ip>/data
  // ---------------------------------------------------------------------------

  Future<void> _pollEsp() async {
    if (_inFlight) return; // previous request still running
    _inFlight = true;
    final epoch = _epoch;

    try {
      final response = await _client
          .get(Uri.parse('http://$_ip/data'))
          .timeout(Cfg.requestTimeout);

      if (!mounted || epoch != _epoch) return; // settings changed meanwhile
      if (response.statusCode != 200) {
        throw http.ClientException('HTTP ${response.statusCode}');
      }

      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Unexpected JSON payload');
      }

      final sample = ObdData.fromJson(decoded);
      _failCount = 0;
      setState(() {
        _data = sample;
        // ESP32 answered. Is the ECU also answering the ESP32?
        _link = sample.ecuConnected
            ? LinkState.ecuConnected
            : LinkState.espOnly;
      });
    } catch (_) {
      // Timeout, socket error, bad JSON, non-200 ... all handled the same way.
      if (!mounted || epoch != _epoch) return;
      _failCount++;
      if (_failCount >= Cfg.maxMissedPolls) {
        setState(() {
          _link = LinkState.disconnected;
          _data = null;
        });
      }
    } finally {
      if (epoch == _epoch) _inFlight = false;
    }
  }

  /// Invalidate any pending request and clear link bookkeeping.
  void _resetLink() {
    _epoch++;
    _inFlight = false;
    _failCount = 0;
  }

  // ---------------------------------------------------------------------------
  //  Demo / simulation mode
  // ---------------------------------------------------------------------------

  void _initSim() {
    _simClock = 0;
    _simSpeed = 0;
    _simTarget = 0;
    _simTargetTimer = 2;
    _simRpm = 860;
    _simCoolant = 72;
    _simOverheat = false;
  }

  /// Rough 1.4 L Aveo gearing: rpm per km/h in each gear, with shift points.
  double _rpmPerKmh(double speed) {
    if (speed < 20) return 110; // 1st
    if (speed < 38) return 68; // 2nd
    if (speed < 58) return 48; // 3rd
    if (speed < 80) return 37; // 4th
    return 30; // 5th
  }

  /// Advances the simulated car by one poll interval and publishes the sample.
  void _tickDemo() {
    final dt = Cfg.pollInterval.inMilliseconds / 1000.0;
    _simClock += dt;

    // Pick a new driving target every few seconds (stop, city, road, highway).
    _simTargetTimer -= dt;
    if (_simTargetTimer <= 0) {
      const targets = <double>[0, 25, 45, 60, 80, 100, 120];
      _simTarget = targets[_rng.nextInt(targets.length)];
      _simTargetTimer = 3 + _rng.nextDouble() * 5;
    }

    // Speed eases toward the target with a little jitter.
    final accel = _simTarget - _simSpeed;
    _simSpeed = math.max(
      0,
      _simSpeed + accel * 0.22 + (_rng.nextDouble() - 0.5) * 0.6,
    );
    if (_simTarget == 0 && _simSpeed < 0.8) _simSpeed = 0;

    // RPM follows road speed through the gearbox, plus a throttle-load bump
    // while accelerating and a gentle wobble around idle.
    final idle = 860 + 40 * math.sin(_simClock * 2);
    final load = accel.clamp(0.0, 40.0) * 9.0;
    final desiredRpm =
        math.max(idle, _simSpeed * _rpmPerKmh(_simSpeed)) +
        load +
        (_rng.nextDouble() - 0.5) * 50;
    _simRpm += (desiredRpm - _simRpm) * 0.55;
    _simRpm = _simRpm.clamp(0.0, Cfg.maxRpm).toDouble();

    // Coolant warms up to ~90 C; "overheat" switch pushes it past 100 C.
    final coolantTarget =
        _simOverheat ? 108.0 : 90 + 2 * math.sin(_simClock * 0.15);
    final rate = _simOverheat ? 0.08 : 0.04;
    _simCoolant +=
        (coolantTarget - _simCoolant) * rate + (_rng.nextDouble() - 0.5) * 0.2;

    // Alternator voltage with slight ripple.
    final battery = 13.9 +
        0.12 * math.sin(_simClock * 0.7) +
        (_rng.nextDouble() - 0.5) * 0.04;

    if (!mounted) return;
    setState(() {
      _link = LinkState.demo;
      _data = ObdData(
        ecuConnected: true,
        rpm: _simRpm,
        speed: _simSpeed,
        coolant: _simCoolant,
        battery: battery,
      );
    });
  }

  void _setDemo(bool on) {
    _resetLink();
    setState(() {
      _demo = on;
      _data = null;
      _link = on ? LinkState.demo : LinkState.disconnected;
      if (on) _initSim();
    });
    _onTick(); // show data right away
  }

  // ---------------------------------------------------------------------------
  //  Settings dialog (ESP32 IP)
  // ---------------------------------------------------------------------------

  Future<void> _editIp() async {
    final result = await showDialog<String>(
      context: context,
      builder: (_) => IpDialog(initial: _ip),
    );
    if (result == null || result == _ip || !mounted) return;
    _resetLink();
    setState(() {
      _ip = result;
      if (!_demo) {
        _data = null;
        _link = LinkState.disconnected;
      }
    });
    _onTick();
  }

  // ---------------------------------------------------------------------------
  //  Build
  // ---------------------------------------------------------------------------

  /// Values are shown only when they are real/live (ECU connected or demo).
  ObdData? get _live =>
      (_link == LinkState.ecuConnected || _link == LinkState.demo)
          ? _data
          : null;

  @override
  Widget build(BuildContext context) {
    final d = _live;

    return Scaffold(
      backgroundColor: Pal.bg,
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildHeader(),
              const SizedBox(height: 12),
              _buildStatusRow(),
              const SizedBox(height: 12),
              if (_link != LinkState.demo) ...[
                _WifiBanner(link: _link),
                const SizedBox(height: 12),
              ],
              _RpmGauge(rpm: d?.rpm),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: _buildSpeedCard(d?.speed)),
                  const SizedBox(width: 12),
                  Expanded(child: _buildCoolantCard(d?.coolant)),
                ],
              ),
              const SizedBox(height: 12),
              _buildBatteryCard(d?.battery),
              const SizedBox(height: 12),
              _buildDemoCard(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader() {
    return Row(
      children: [
        const Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Aveo OBD2 scanner',
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w600,
                  color: Pal.text,
                  letterSpacing: -0.2,
                ),
              ),
              SizedBox(height: 2),
              Text(
                '2010 Chevrolet Aveo, KWP2000 over K-Line',
                style: TextStyle(fontSize: 13, color: Pal.textDim),
              ),
            ],
          ),
        ),
        IconButton(
          tooltip: 'ESP32 address',
          onPressed: _editIp,
          icon: const Icon(Icons.settings_outlined, color: Pal.textDim),
        ),
      ],
    );
  }

  Widget _buildStatusRow() {
    final (Color color, String label) = switch (_link) {
      LinkState.ecuConnected => (Pal.ok, 'Connected to ECU'),
      LinkState.espOnly => (Pal.warn, 'ESP32 Reachable - Waiting for ECU'),
      LinkState.disconnected => (Pal.bad, 'Disconnected'),
      LinkState.demo => (Pal.demo, 'Demo mode, simulated data'),
    };

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _StatusBadge(color: color, label: label),
        InkWell(
          onTap: _editIp,
          borderRadius: BorderRadius.circular(20),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Pal.panelBorder),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.router_outlined, size: 15, color: Pal.textDim),
                const SizedBox(width: 6),
                Text(
                  _ip,
                  style: const TextStyle(
                    fontSize: 13,
                    color: Pal.text,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(width: 6),
                const Icon(Icons.edit_outlined, size: 14, color: Pal.textDim),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSpeedCard(double? speed) {
    return _MetricCard(
      icon: Icons.speed_rounded,
      label: 'Vehicle speed',
      valueText: speed == null ? '--' : speed.round().toString(),
      unit: 'km/h',
      fraction: speed == null ? 0 : speed / Cfg.maxSpeed,
      color: Pal.text,
    );
  }

  Widget _buildCoolantCard(double? t) {
    Color color = Pal.ice;
    String? caption;
    bool alert = false;
    if (t != null) {
      if (t > Cfg.coolantCritical) {
        color = Pal.bad;
        caption = 'Overheating';
        alert = true;
      } else if (t > Cfg.coolantWarn) {
        color = Pal.warn;
        caption = 'Running warm';
        alert = true;
      } else if (t < 60) {
        caption = 'Warming up';
      } else {
        caption = 'Normal';
      }
    }
    return _MetricCard(
      icon: Icons.thermostat_rounded,
      label: 'Coolant',
      valueText: t == null ? '--' : t.round().toString(),
      unit: '°C',
      fraction: t == null ? 0 : ((t - 40) / 90).clamp(0.0, 1.0).toDouble(),
      color: color,
      caption: caption,
      alert: alert,
    );
  }

  Widget _buildBatteryCard(double? v) {
    Color color = Pal.ok;
    String? caption;
    bool alert = false;
    if (v != null) {
      if (v < 11.8) {
        color = Pal.bad;
        caption = 'Very low, check battery and alternator';
        alert = true;
      } else if (v < 12.2) {
        color = Pal.warn;
        caption = 'Low voltage';
        alert = true;
      } else if (v < 13.2) {
        caption = 'Resting voltage, engine not charging';
      } else if (v <= 14.8) {
        caption = 'Charging normally';
      } else {
        color = Pal.bad;
        caption = 'Overcharging, check regulator';
        alert = true;
      }
    }
    return _MetricCard(
      icon: Icons.battery_charging_full_rounded,
      label: 'Battery voltage',
      valueText: v == null ? '--' : v.toStringAsFixed(1),
      unit: 'V',
      fraction: v == null ? 0 : ((v - 10) / 6).clamp(0.0, 1.0).toDouble(),
      color: color,
      caption: caption,
      alert: alert,
    );
  }

  Widget _buildDemoCard() {
    return _Panel(
      borderColor: _demo ? Pal.demo.withAlpha(140) : Pal.panelBorder,
      child: Column(
        children: [
          Row(
            children: [
              Icon(Icons.play_circle_outline_rounded,
                  color: _demo ? Pal.demo : Pal.textDim),
              const SizedBox(width: 12),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Demo mode',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: Pal.text,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'Simulates RPM, speed and temperature without the car',
                      style: TextStyle(fontSize: 12.5, color: Pal.textDim),
                    ),
                  ],
                ),
              ),
              Switch(
                value: _demo,
                onChanged: _setDemo,
                activeThumbColor: Pal.demo,
              ),
            ],
          ),
          if (_demo) ...[
            const Divider(height: 24, color: Pal.panelBorder),
            Row(
              children: [
                const SizedBox(width: 36),
                const Expanded(
                  child: Text(
                    'Simulate overheating',
                    style: TextStyle(fontSize: 14, color: Pal.text),
                  ),
                ),
                Switch(
                  value: _simOverheat,
                  onChanged: (v) => setState(() => _simOverheat = v),
                  activeThumbColor: Pal.bad,
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

// -----------------------------------------------------------------------------
//  IP address dialog
// -----------------------------------------------------------------------------

class IpDialog extends StatefulWidget {
  final String initial;
  const IpDialog({super.key, required this.initial});

  @override
  State<IpDialog> createState() => _IpDialogState();
}

class _IpDialogState extends State<IpDialog> {
  late final TextEditingController _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initial);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// Cleans user input ("http://192.168.4.1/" -> "192.168.4.1") and validates
  /// it as a host name / IPv4 address with an optional port. Returns null if
  /// invalid.
  static String? normalize(String raw) {
    var s = raw.trim().replaceFirst(RegExp(r'^https?://', caseSensitive: false), '');
    s = s.split('/').first;
    final valid = RegExp(r'^[A-Za-z0-9]([A-Za-z0-9.\-]*[A-Za-z0-9])?(:\d{1,5})?$');
    return valid.hasMatch(s) ? s : null;
  }

  void _save() {
    final ip = normalize(_controller.text);
    if (ip == null) {
      setState(() => _error = 'Enter an address like 192.168.4.1');
      return;
    }
    Navigator.of(context).pop(ip);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('ESP32 address'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _save(),
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
            decoration: InputDecoration(
              labelText: 'IP address',
              hintText: Cfg.defaultIp,
              errorText: _error,
              helperText: 'Telemetry is read from http://<address>/data',
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: () => setState(() {
              _controller.text = Cfg.defaultIp;
              _error = null;
            }),
            child: const Text('Use default (${Cfg.defaultIp})'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}

// -----------------------------------------------------------------------------
//  Reusable widgets
// -----------------------------------------------------------------------------

/// Rounded dark panel used by every card.
class _Panel extends StatelessWidget {
  final Widget child;
  final Color borderColor;
  final Color fill;
  final EdgeInsetsGeometry padding;

  const _Panel({
    required this.child,
    this.borderColor = Pal.panelBorder,
    this.fill = Pal.panel,
    this.padding = const EdgeInsets.all(16),
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      padding: padding,
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: borderColor),
      ),
      child: child,
    );
  }
}

/// Colour-coded connection badge.
class _StatusBadge extends StatelessWidget {
  final Color color;
  final String label;
  const _StatusBadge({required this.color, required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: color.withAlpha(32),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withAlpha(150)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Reminder about Wi-Fi / mobile-data auto switching on Samsung phones.
class _WifiBanner extends StatelessWidget {
  final LinkState link;
  const _WifiBanner({required this.link});

  @override
  Widget build(BuildContext context) {
    final reachable =
        link == LinkState.ecuConnected || link == LinkState.espOnly;
    final color = reachable ? Pal.ice : Pal.warn;
    final text = reachable
        ? 'Keep Wi-Fi connected to ${Cfg.apSsid}. If Android offers to '
            'switch to mobile data because there is no internet, stay on '
            'Wi-Fi.'
        : 'Join the ${Cfg.apSsid} Wi-Fi network, then turn off Switch to '
            'mobile data (Settings > Connections > Wi-Fi > Intelligent '
            'Wi-Fi) so Android does not leave it.';

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withAlpha(20),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withAlpha(70)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(reachable ? Icons.wifi_rounded : Icons.wifi_find_rounded,
              size: 20, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 12.5,
                height: 1.35,
                color: Pal.text,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Number + unit + progress bar card (speed, coolant, battery).
class _MetricCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final String valueText;
  final String unit;
  final double fraction; // 0..1 for the bar
  final Color color;
  final String? caption;
  final bool alert;

  const _MetricCard({
    required this.icon,
    required this.label,
    required this.valueText,
    required this.unit,
    required this.fraction,
    required this.color,
    this.caption,
    this.alert = false,
  });

  @override
  Widget build(BuildContext context) {
    return _Panel(
      borderColor: alert ? color.withAlpha(200) : Pal.panelBorder,
      fill: alert ? Color.alphaBlend(color.withAlpha(22), Pal.panel) : Pal.panel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: alert ? color : Pal.textDim),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, color: Pal.textDim),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    valueText,
                    style: TextStyle(
                      fontSize: 52,
                      height: 1.0,
                      fontWeight: FontWeight.w300,
                      color: alert ? color : Pal.text,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(unit,
                  style: const TextStyle(fontSize: 15, color: Pal.textDim)),
            ],
          ),
          const SizedBox(height: 14),
          TweenAnimationBuilder<double>(
            tween: Tween<double>(end: fraction.clamp(0.0, 1.0).toDouble()),
            duration: const Duration(milliseconds: 400),
            curve: Curves.easeOut,
            builder: (context, v, _) => ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: v,
                minHeight: 6,
                backgroundColor: const Color(0xFF1E1E21),
                valueColor: AlwaysStoppedAnimation<Color>(color),
              ),
            ),
          ),
          if (caption != null) ...[
            const SizedBox(height: 10),
            Text(
              caption!,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: alert ? color : Pal.textDim,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// -----------------------------------------------------------------------------
//  RPM gauge (custom painted 270-degree arc)
// -----------------------------------------------------------------------------

class _RpmGauge extends StatelessWidget {
  final double? rpm;
  const _RpmGauge({required this.rpm});

  static const double _height = 250;

  @override
  Widget build(BuildContext context) {
    final inRedline = (rpm ?? 0) >= Cfg.redlineRpm;

    return _Panel(
      padding: EdgeInsets.zero,
      child: SizedBox(
        height: _height,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final size = Size(constraints.maxWidth, _height);
            final geo = _RpmGaugePainter.geometry(size);

            return TweenAnimationBuilder<double>(
              tween: Tween<double>(end: rpm ?? 0),
              duration: const Duration(milliseconds: 400),
              curve: Curves.easeOut,
              builder: (context, animated, _) {
                return Stack(
                  children: [
                    Positioned.fill(
                      child: CustomPaint(
                        painter: _RpmGaugePainter(
                          value: animated,
                          accent: inRedline ? Pal.bad : Pal.ice,
                        ),
                      ),
                    ),
                    // Digital readout in the centre of the dial.
                    Positioned(
                      left: 0,
                      right: 0,
                      top: geo.center.dy - 42,
                      child: Column(
                        children: [
                          Text(
                            rpm == null ? '--' : rpm!.round().toString(),
                            style: TextStyle(
                              fontSize: 60,
                              height: 1.0,
                              fontWeight: FontWeight.w200,
                              color: inRedline ? Pal.bad : Pal.text,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ],
                            ),
                          ),
                          const SizedBox(height: 4),
                          const Text(
                            'Engine rpm',
                            style: TextStyle(fontSize: 13, color: Pal.textDim),
                          ),
                        ],
                      ),
                    ),
                  ],
                );
              },
            );
          },
        ),
      ),
    );
  }
}

class _Geo {
  final Offset center;
  final double radius;
  const _Geo(this.center, this.radius);
}

class _RpmGaugePainter extends CustomPainter {
  final double value;
  final Color accent;

  _RpmGaugePainter({required this.value, required this.accent});

  // Dial spans 270 degrees, opening at the bottom.
  static const double _start = 135 * math.pi / 180;
  static const double _sweep = 270 * math.pi / 180;
  static const double _stroke = 12;

  /// Shared with the widget so the digital readout sits at the dial centre.
  static _Geo geometry(Size size) {
    const margin = 18.0;
    final radius = math.min(
      size.width / 2 - margin,
      (size.height - 2 * margin) / 1.707, // 1 + sin(45 deg)
    );
    return _Geo(Offset(size.width / 2, margin + radius), radius);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final geo = geometry(size);
    final c = geo.center;
    final r = geo.radius;
    final rect = Rect.fromCircle(center: c, radius: r);

    // Background track.
    canvas.drawArc(
      rect,
      _start,
      _sweep,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = _stroke
        ..strokeCap = StrokeCap.round
        ..color = const Color(0xFF1B1B1E),
    );

    // Redline zone (dim red) from redline to max.
    final redStart = _start + _sweep * (Cfg.redlineRpm / Cfg.maxRpm);
    final redSweep = _sweep * (1 - Cfg.redlineRpm / Cfg.maxRpm);
    canvas.drawArc(
      rect,
      redStart,
      redSweep,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = _stroke
        ..strokeCap = StrokeCap.butt
        ..color = Pal.bad.withAlpha(70),
    );

    // Value arc with a soft glow underneath.
    final fraction = (value / Cfg.maxRpm).clamp(0.0, 1.0).toDouble();
    if (fraction > 0.004) {
      canvas.drawArc(
        rect,
        _start,
        _sweep * fraction,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = _stroke + 8
          ..strokeCap = StrokeCap.round
          ..color = accent.withAlpha(60)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
      );
      canvas.drawArc(
        rect,
        _start,
        _sweep * fraction,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = _stroke
          ..strokeCap = StrokeCap.round
          ..color = accent,
      );
    }

    // Ticks every 500 rpm, labels every 1000 rpm (x1000).
    final steps = (Cfg.maxRpm / 500).round();
    for (var i = 0; i <= steps; i++) {
      final t = i / steps;
      final angle = _start + _sweep * t;
      final dir = Offset(math.cos(angle), math.sin(angle));
      final major = i.isEven;
      final inRed = t * Cfg.maxRpm >= Cfg.redlineRpm;

      canvas.drawLine(
        c + dir * (r - 16),
        c + dir * (r - (major ? 27 : 21)),
        Paint()
          ..strokeWidth = major ? 2 : 1
          ..color = inRed ? Pal.bad.withAlpha(210) : const Color(0xFF55555B),
      );

      if (major) {
        final tp = TextPainter(
          text: TextSpan(
            text: '${(t * Cfg.maxRpm / 1000).round()}',
            style: TextStyle(
              fontSize: 13,
              color: inRed ? Pal.bad : Pal.textDim,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        final p = c + dir * (r - 44);
        tp.paint(canvas, p - Offset(tp.width / 2, tp.height / 2));
      }
    }

    // Unit hint under the dial's lower opening.
    final unit = TextPainter(
      text: const TextSpan(
        text: 'x1000',
        style: TextStyle(fontSize: 11, color: Pal.textDim),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    unit.paint(
      canvas,
      Offset(c.dx - unit.width / 2, c.dy + r * 0.78 - unit.height / 2),
    );
  }

  @override
  bool shouldRepaint(covariant _RpmGaugePainter old) =>
      old.value != value || old.accent != accent;
}
