import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------------------
// Vizio SmartCast client (local HTTPS API, PIN pairing)
// ---------------------------------------------------------------------------

class K {
  final int set;
  final int code;
  const K(this.set, this.code);
}

class Keys {
  static const volUp = K(5, 1);
  static const volDown = K(5, 0);
  static const mute = K(5, 4);
  static const chUp = K(8, 1);
  static const chDown = K(8, 0);
  static const chPrev = K(8, 2);
  static const power = K(11, 2);
  static const input = K(7, 1);
  static const up = K(3, 8);
  static const down = K(3, 0);
  static const left = K(3, 1);
  static const right = K(3, 7);
  static const ok = K(3, 2);
  static const back = K(4, 0);
  static const menu = K(4, 8);
  static const home = K(4, 3);
  static const info = K(4, 6);
  static const cc = K(4, 4);
  static const pic = K(6, 0);
  static const exit = K(9, 0);
  static const play = K(2, 3);
  static const pause = K(2, 2);
  static const rewind = K(2, 1);
  static const fastForward = K(2, 0);
  static const dash = K(0, 45);
  static K digit(int n) => K(0, 48 + n);
}

class VizioClient {
  VizioClient({required this.host, this.port = 7345, this.authToken});

  final String host;
  int port;
  String? authToken;

  static const _deviceId = 'adfree-remote-app';
  static const _deviceName = 'Ad-Free Remote';

  Future<Map<String, dynamic>> _put(String path, Map body,
      {bool auth = false}) async {
    final client = HttpClient();
    client.badCertificateCallback = (cert, h, p) => true; // TV uses self-signed cert
    client.connectionTimeout = const Duration(seconds: 4);
    try {
      final req = await client.putUrl(Uri.parse('https://$host:$port$path'));
      req.headers.contentType = ContentType.json;
      if (auth && authToken != null) req.headers.set('AUTH', authToken!);
      req.add(utf8.encode(jsonEncode(body)));
      final res = await req.close().timeout(const Duration(seconds: 6));
      final text = await res.transform(utf8.decoder).join();
      final decoded = jsonDecode(text);
      return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    } finally {
      client.close(force: true);
    }
  }

  /// Makes the TV show a PIN. Returns the pairing request token.
  Future<int> startPairing() async {
    Object? lastError;
    for (final p in [7345, 9000]) {
      port = p;
      try {
        final r = await _put('/pairing/start',
            {'DEVICE_NAME': _deviceName, 'DEVICE_ID': _deviceId});
        final item = r['ITEM'];
        if (item is Map && item['PAIRING_REQ_TOKEN'] != null) {
          final t = item['PAIRING_REQ_TOKEN'];
          return t is int ? t : int.parse(t.toString());
        }
        lastError = 'Unexpected reply';
      } catch (e) {
        lastError = e;
      }
    }
    throw Exception('Could not reach TV: $lastError');
  }

  Future<String> finishPairing(int reqToken, String pin) async {
    final r = await _put('/pairing/pair', {
      'DEVICE_ID': _deviceId,
      'CHALLENGE_TYPE': 1,
      'RESPONSE_VALUE': pin,
      'PAIRING_REQ_TOKEN': reqToken,
    });
    final item = r['ITEM'];
    if (item is Map && item['AUTH_TOKEN'] != null) {
      return item['AUTH_TOKEN'].toString();
    }
    throw Exception('PIN rejected');
  }

  bool _ok(Map<String, dynamic> r) =>
      (r['STATUS'] as Map?)?['RESULT'] == 'SUCCESS';

  Future<bool> key(K k) async {
    final r = await _put(
        '/key_command/',
        {
          'KEYLIST': [
            {'CODESET': k.set, 'CODE': k.code, 'ACTION': 'KEYPRESS'}
          ]
        },
        auth: true);
    return _ok(r);
  }

  Future<bool> launchApp(int nameSpace, String appId, {String? msg}) async {
    final r = await _put(
        '/app/launch',
        {
          'VALUE': {
            'NAME_SPACE': nameSpace,
            'APP_ID': appId,
            'MESSAGE': msg ?? 'None'
          }
        },
        auth: true);
    return _ok(r);
  }
}

// ---------------------------------------------------------------------------
// Automatic TV discovery
// ---------------------------------------------------------------------------

class FoundTv {
  final String ip;
  final String name;
  const FoundTv(this.ip, this.name);
}

Future<bool> _portOpen(String ip, int port) async {
  try {
    final s = await Socket.connect(ip, port,
        timeout: const Duration(milliseconds: 700));
    s.destroy();
    return true;
  } catch (_) {
    return false;
  }
}

Future<bool> _isVizio(String ip) async =>
    (await _portOpen(ip, 7345)) || (await _portOpen(ip, 9000));

Future<String?> _friendlyName(String url) async {
  final c = HttpClient();
  c.connectionTimeout = const Duration(seconds: 2);
  try {
    final req = await c.getUrl(Uri.parse(url));
    final res = await req.close().timeout(const Duration(seconds: 3));
    final body = await res.transform(utf8.decoder).join();
    final m = RegExp(r'<friendlyName>([^<]*)</friendlyName>').firstMatch(body);
    return m?.group(1);
  } catch (_) {
    return null;
  } finally {
    c.close(force: true);
  }
}

/// SSDP search for cast/DIAL devices. Returns ip -> description URL.
Future<Map<String, String>> _ssdpSearch() async {
  final found = <String, String>{};
  RawDatagramSocket? sock;
  try {
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    sock = s;
    final sub = s.listen((event) {
      if (event == RawSocketEvent.read) {
        final d = s.receive();
        if (d == null) return;
        final text = utf8.decode(d.data, allowMalformed: true);
        final loc = RegExp(r'^location:\s*(.+)$',
                caseSensitive: false, multiLine: true)
            .firstMatch(text)
            ?.group(1)
            ?.trim();
        found[d.address.address] = loc ?? '';
      }
    });
    const msg = 'M-SEARCH * HTTP/1.1\r\n'
        'HOST: 239.255.255.250:1900\r\n'
        'MAN: "ssdp:discover"\r\n'
        'MX: 2\r\n'
        'ST: urn:dial-multiscreen-org:service:dial:1\r\n\r\n';
    final data = utf8.encode(msg);
    final dest = InternetAddress('239.255.255.250');
    s.send(data, dest, 1900);
    await Future.delayed(const Duration(milliseconds: 500));
    s.send(data, dest, 1900);
    await Future.delayed(const Duration(seconds: 3));
    await sub.cancel();
  } catch (_) {
    // ignore; we fall back to a subnet scan
  } finally {
    sock?.close();
  }
  return found;
}

/// Fallback: probe every address on the phone's Wi-Fi /24 for the Vizio API.
Future<List<String>> _subnetSweep() async {
  final out = <String>[];
  final bases = <String>{};
  try {
    final ifaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
    for (final i in ifaces) {
      if (!i.name.toLowerCase().startsWith('wlan')) continue;
      for (final a in i.addresses) {
        final p = a.address.split('.');
        if (p.length == 4) bases.add('${p[0]}.${p[1]}.${p[2]}');
      }
    }
  } catch (_) {}
  for (final base in bases) {
    for (var start = 1; start <= 254; start += 64) {
      final end = (start + 63) > 254 ? 254 : start + 63;
      final futures = <Future<void>>[];
      for (var h = start; h <= end; h++) {
        final ip = '$base.$h';
        futures.add(() async {
          if (await _isVizio(ip)) out.add(ip);
        }());
      }
      await Future.wait(futures);
    }
  }
  return out;
}

Future<List<FoundTv>> discoverTvs() async {
  final tvs = <FoundTv>[];
  final ssdp = await _ssdpSearch();
  for (final e in ssdp.entries) {
    if (await _isVizio(e.key)) {
      final name = e.value.isEmpty ? null : await _friendlyName(e.value);
      tvs.add(FoundTv(e.key, name ?? 'Vizio TV'));
    }
  }
  if (tvs.isEmpty) {
    for (final ip in await _subnetSweep()) {
      final name = await _friendlyName('http://$ip:8008/ssdp/device-desc.xml');
      tvs.add(FoundTv(ip, name ?? 'Vizio TV'));
    }
  }
  return tvs;
}

// ---------------------------------------------------------------------------
// Shortcut catalog (edit this list to add more)
// ---------------------------------------------------------------------------

const _grayBg = Color(0xFF2E2E2E);

class Shortcut {
  final String id;
  final String label; // shown in the editor
  final IconData icon;
  final String pill; // text on the remote button
  final Color bg;
  final Color fg;
  final K? key;
  final int? ns;
  final String? appId;
  final String? msg;
  final int? altNs; // second namespace to try if the first is rejected
  const Shortcut(this.id, this.label, this.icon, this.pill, this.bg, this.fg,
      {this.key, this.ns, this.appId, this.msg, this.altNs});
  bool get isApp => appId != null;
}

const catalog = <Shortcut>[
  Shortcut('netflix', 'Netflix', Icons.movie, 'NETFLIX', Color(0xFFFFFFFF),
      Color(0xFFE50914),
      ns: 3, appId: '1'),
  Shortcut('prime', 'Prime Video', Icons.video_library, 'prime video',
      Color(0xFF1A98FF), Color(0xFFFFFFFF),
      ns: 4, appId: '4', altNs: 2),
  Shortcut('disney', 'Disney+', Icons.stars, 'Disney+', Color(0xFF1B3FBF),
      Color(0xFFFFFFFF),
      ns: 4, appId: '75'),
  Shortcut('hulu', 'Hulu', Icons.live_tv, 'hulu', Color(0xFF1CE783),
      Color(0xFF0B0C0F),
      ns: 4,
      appId: '3',
      msg:
          'https://viziosmartcast.app.hulu.com/livingroom/viziosmartcast/1/index.html#initialize',
      altNs: 2),
  Shortcut('youtube', 'YouTube', Icons.smart_display, 'YouTube',
      Color(0xFFE62117), Color(0xFFFFFFFF),
      ns: 5, appId: '1'),
  Shortcut('vudu', 'Vudu', Icons.local_movies, 'VUDU', Color(0xFF3A8DDE),
      Color(0xFFFFFFFF),
      ns: 4,
      appId: '31',
      msg: 'https://my.vudu.com/castReceiver/index.html?launch-source=app-icon'),
  Shortcut('watchfree', 'WatchFree+', Icons.tv, 'WatchFree+', Color(0xFF0E2F33),
      Color(0xFF5ED6E0),
      ns: 2, appId: '22'),
  Shortcut('plex', 'Plex', Icons.dns, 'PLEX', Color(0xFFE5A00D),
      Color(0xFF111111),
      ns: 4, appId: '9'),
  Shortcut('smartcast', 'SmartCast Home', Icons.cast, 'SMARTCAST', _grayBg,
      Color(0xFFFFFFFF),
      key: Keys.home),
  Shortcut('input', 'Input', Icons.input, 'INPUT', _grayBg, Color(0xFFFFFFFF),
      key: Keys.input),
  Shortcut('menu', 'Menu', Icons.menu, 'MENU', _grayBg, Color(0xFFFFFFFF),
      key: Keys.menu),
  Shortcut('exit', 'Exit', Icons.close, 'EXIT', _grayBg, Color(0xFFFFFFFF),
      key: Keys.exit),
  Shortcut('play', 'Play', Icons.play_arrow, 'PLAY', _grayBg,
      Color(0xFFFFFFFF),
      key: Keys.play),
  Shortcut('pause', 'Pause', Icons.pause, 'PAUSE', _grayBg, Color(0xFFFFFFFF),
      key: Keys.pause),
  Shortcut('rewind', 'Rewind', Icons.fast_rewind, 'REWIND', _grayBg,
      Color(0xFFFFFFFF),
      key: Keys.rewind),
  Shortcut('ff', 'Fast Forward', Icons.fast_forward, 'FF', _grayBg,
      Color(0xFFFFFFFF),
      key: Keys.fastForward),
];

const defaultShortcuts = ['netflix', 'prime', 'disney', 'hulu', 'youtube', 'vudu'];

Shortcut? shortcutById(String id) {
  for (final s in catalog) {
    if (s.id == id) return s;
  }
  return null;
}

// ---------------------------------------------------------------------------
// App + state
// ---------------------------------------------------------------------------

void main() => runApp(const VizioRemoteApp());

class VizioRemoteApp extends StatelessWidget {
  const VizioRemoteApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Vizio Remote',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
            colorSchemeSeed: Colors.indigo,
            brightness: Brightness.dark,
            scaffoldBackgroundColor: Colors.black,
            useMaterial3: true),
        home: const Root(),
      );
}

class Root extends StatefulWidget {
  const Root({super.key});
  @override
  State<Root> createState() => _RootState();
}

class _RootState extends State<Root> {
  SharedPreferences? _prefs;
  VizioClient? _client;
  List<String> _shortcuts = List.of(defaultShortcuts);
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    final host = p.getString('host');
    final token = p.getString('token');
    setState(() {
      _prefs = p;
      _shortcuts = p.getStringList('shortcuts') ?? List.of(defaultShortcuts);
      if (host != null && token != null) {
        _client = VizioClient(
            host: host, port: p.getInt('port') ?? 7345, authToken: token);
      }
      _loaded = true;
    });
  }

  Future<void> _paired(VizioClient c) async {
    await _prefs!.setString('host', c.host);
    await _prefs!.setInt('port', c.port);
    await _prefs!.setString('token', c.authToken!);
    setState(() => _client = c);
  }

  Future<void> _unpair() async {
    await _prefs!.remove('host');
    await _prefs!.remove('token');
    setState(() => _client = null);
  }

  Future<void> _saveShortcuts(List<String> s) async {
    await _prefs!.setStringList('shortcuts', s);
    setState(() => _shortcuts = s);
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_client == null) return SetupPage(onPaired: _paired);
    return RemotePage(
      client: _client!,
      shortcuts: _shortcuts,
      onShortcutsChanged: _saveShortcuts,
      onUnpair: _unpair,
    );
  }
}

// ---------------------------------------------------------------------------
// Setup: auto-discovery + pairing
// ---------------------------------------------------------------------------

class SetupPage extends StatefulWidget {
  final Future<void> Function(VizioClient) onPaired;
  const SetupPage({super.key, required this.onPaired});
  @override
  State<SetupPage> createState() => _SetupPageState();
}

class _SetupPageState extends State<SetupPage> {
  final _host = TextEditingController();
  final _pin = TextEditingController();
  List<FoundTv> _found = [];
  bool _scanning = false;
  bool _scanned = false;
  VizioClient? _client;
  int? _reqToken;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  @override
  void dispose() {
    _host.dispose();
    _pin.dispose();
    super.dispose();
  }

  Future<void> _scan() async {
    setState(() {
      _scanning = true;
      _found = [];
      _error = null;
    });
    List<FoundTv> r = [];
    try {
      r = await discoverTvs();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _found = r;
      _scanning = false;
      _scanned = true;
    });
  }

  Future<void> _start(String host) async {
    if (host.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final c = VizioClient(host: host);
    try {
      final t = await c.startPairing();
      if (mounted) {
        setState(() {
          _client = c;
          _reqToken = t;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error =
            "Couldn't reach the TV at $host. Make sure it's on and your phone is on the same Wi-Fi.");
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _finish() async {
    final pin = _pin.text.trim();
    if (pin.isEmpty || _client == null || _reqToken == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final token = await _client!.finishPairing(_reqToken!, pin);
      _client!.authToken = token;
      await widget.onPaired(_client!);
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'That PIN was rejected. Try again, or start over.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pairing = _client != null;
    return Scaffold(
      appBar: AppBar(title: const Text('Connect to your Vizio TV')),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: ListView(
          children: [
            if (!pairing) ...[
              const Text(
                  'Turn your TV on and make sure your phone is on the same Wi-Fi.'),
              const SizedBox(height: 16),
              if (_scanning)
                const Row(children: [
                  SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2)),
                  SizedBox(width: 12),
                  Text('Looking for Vizio TVs...'),
                ]),
              for (final tv in _found)
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.tv),
                    title: Text(tv.name),
                    subtitle: Text(tv.ip),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _busy ? null : () => _start(tv.ip),
                  ),
                ),
              if (_scanned && _found.isEmpty)
                const Text('No TVs found. Try again, or enter the IP address below.'),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                  onPressed: _scanning || _busy ? null : _scan,
                  icon: const Icon(Icons.refresh),
                  label: const Text('Scan again')),
              const SizedBox(height: 8),
              ExpansionTile(
                title: const Text('Enter IP address manually'),
                children: [
                  TextField(
                    controller: _host,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                        labelText: 'TV IP address', hintText: '192.168.1.50'),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                      onPressed: _busy ? null : () => _start(_host.text.trim()),
                      child: const Text('Show PIN on TV')),
                  const SizedBox(height: 12),
                ],
              ),
            ] else ...[
              const Text('Type the PIN now showing on your TV screen.'),
              const SizedBox(height: 16),
              TextField(
                controller: _pin,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'PIN'),
              ),
              const SizedBox(height: 16),
              FilledButton(
                  onPressed: _busy ? null : _finish, child: const Text('Pair')),
              TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                            _client = null;
                            _reqToken = null;
                            _pin.clear();
                            _error = null;
                          }),
                  child: const Text('Start over')),
            ],
            if (_busy)
              const Padding(
                  padding: EdgeInsets.only(top: 16),
                  child: Center(child: CircularProgressIndicator())),
            if (_error != null)
              Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Text(_error!,
                      style: TextStyle(color: Theme.of(context).colorScheme.error))),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Remote widgets
// ---------------------------------------------------------------------------

const _btnBg = Color(0xFF262626);
const _btnBorder = Color(0xFF3C3C3C);

Widget _txt(String s, {double size = 12, Color color = Colors.white}) => Text(
      s,
      textAlign: TextAlign.center,
      style: TextStyle(fontSize: size, fontWeight: FontWeight.w800, color: color),
    );

class RBtn extends StatefulWidget {
  final Widget child;
  final VoidCallback onFire;
  final bool repeat;
  final double? width;
  final double? height;
  final Color bg;
  final Color? border;
  final double borderWidth;
  final bool circle;

  const RBtn({
    super.key,
    required this.child,
    required this.onFire,
    this.repeat = false,
    this.width,
    this.height,
    this.bg = _btnBg,
    this.border = _btnBorder,
    this.borderWidth = 1.5,
    this.circle = false,
  });

  @override
  State<RBtn> createState() => _RBtnState();
}

class _RBtnState extends State<RBtn> {
  Timer? _timer;
  bool _down = false;

  void _stop() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTapDown: (_) => setState(() => _down = true),
      onTapUp: (_) => setState(() => _down = false),
      onTapCancel: () => setState(() => _down = false),
      onTap: () {
        HapticFeedback.lightImpact();
        widget.onFire();
      },
      onLongPressStart: widget.repeat
          ? (_) {
              HapticFeedback.mediumImpact();
              widget.onFire();
              _timer = Timer.periodic(
                  const Duration(milliseconds: 220), (_) => widget.onFire());
            }
          : null,
      onLongPressEnd: (_) {
        _stop();
        setState(() => _down = false);
      },
      onLongPressCancel: () {
        _stop();
        setState(() => _down = false);
      },
      child: Opacity(
        opacity: _down ? 0.6 : 1,
        child: Container(
          width: widget.width,
          height: widget.height,
          decoration: BoxDecoration(
            color: widget.bg,
            shape: widget.circle ? BoxShape.circle : BoxShape.rectangle,
            borderRadius: widget.circle ? null : BorderRadius.circular(999),
            border: widget.border == null
                ? null
                : Border.all(color: widget.border!, width: widget.borderWidth),
          ),
          alignment: Alignment.center,
          child: widget.child,
        ),
      ),
    );
  }
}

class DPad extends StatefulWidget {
  final void Function(K) onKey;
  const DPad({super.key, required this.onKey});
  @override
  State<DPad> createState() => _DPadState();
}

class _DPadState extends State<DPad> {
  static const double _size = 270;
  Timer? _timer;
  K? _k;

  K _hit(Offset p) {
    final d = p - const Offset(_size / 2, _size / 2);
    if (d.distance < 46) return Keys.ok;
    if (d.dx.abs() > d.dy.abs()) return d.dx > 0 ? Keys.right : Keys.left;
    return d.dy > 0 ? Keys.down : Keys.up;
  }

  bool _isOk(K k) => k.set == Keys.ok.set && k.code == Keys.ok.code;

  void _stop() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const faint = Color(0x33FFFFFF);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (d) => _k = _hit(d.localPosition),
      onTap: () {
        final k = _k;
        if (k != null) {
          HapticFeedback.lightImpact();
          widget.onKey(k);
        }
      },
      onLongPressStart: (d) {
        final k = _hit(d.localPosition);
        HapticFeedback.mediumImpact();
        widget.onKey(k);
        if (!_isOk(k)) {
          _timer = Timer.periodic(
              const Duration(milliseconds: 220), (_) => widget.onKey(k));
        }
      },
      onLongPressEnd: (_) => _stop(),
      onLongPressCancel: _stop,
      child: Container(
        width: _size,
        height: _size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: const Color(0xFF1E1E1E),
          border: Border.all(color: _btnBorder, width: 1.5),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            const Align(
                alignment: Alignment.topCenter,
                child: Padding(
                    padding: EdgeInsets.only(top: 14),
                    child: Icon(Icons.keyboard_arrow_up, color: faint))),
            const Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                    padding: EdgeInsets.only(bottom: 14),
                    child: Icon(Icons.keyboard_arrow_down, color: faint))),
            const Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                    padding: EdgeInsets.only(left: 14),
                    child: Icon(Icons.keyboard_arrow_left, color: faint))),
            const Align(
                alignment: Alignment.centerRight,
                child: Padding(
                    padding: EdgeInsets.only(right: 14),
                    child: Icon(Icons.keyboard_arrow_right, color: faint))),
            Container(
              width: 92,
              height: 92,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: const Color(0xFF2A2A2A),
                border: Border.all(color: _btnBorder, width: 1.5),
              ),
              alignment: Alignment.center,
              child: _txt('OK', size: 16),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Remote page (layout follows the Vizio XRT140 remote)
// ---------------------------------------------------------------------------

class RemotePage extends StatelessWidget {
  final VizioClient client;
  final List<String> shortcuts;
  final ValueChanged<List<String>> onShortcutsChanged;
  final VoidCallback onUnpair;

  const RemotePage({
    super.key,
    required this.client,
    required this.shortcuts,
    required this.onShortcutsChanged,
    required this.onUnpair,
  });

  void _toast(BuildContext context, String msg) {
    final m = ScaffoldMessenger.of(context);
    m.clearSnackBars();
    m.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _run(BuildContext context, Future<bool> Function() f) async {
    try {
      final ok = await f();
      if (!ok && context.mounted) {
        _toast(context, 'The TV rejected that. If this keeps happening, re-pair.');
      }
    } catch (_) {
      if (context.mounted) {
        _toast(context, "Can't reach the TV. Is it on, and are you on the same Wi-Fi?");
      }
    }
  }

  VoidCallback _key(BuildContext c, K k) => () => _run(c, () => client.key(k));

  Future<bool> _fireShortcut(Shortcut s) async {
    if (!s.isApp) return client.key(s.key!);
    final ok = await client.launchApp(s.ns!, s.appId!, msg: s.msg);
    if (ok || s.altNs == null) return ok;
    return client.launchApp(s.altNs!, s.appId!);
  }

  Widget _round(BuildContext c, Widget child, K k, {double size = 56, bool ring = false}) {
    return RBtn(
      circle: true,
      width: size,
      height: size,
      border: ring ? Colors.white : _btnBorder,
      borderWidth: ring ? 2.5 : 1.5,
      onFire: _key(c, k),
      child: child,
    );
  }

  Widget _rocker(BuildContext c, String label, K up, K down) {
    return Container(
      width: 64,
      height: 150,
      decoration: BoxDecoration(
        color: _btnBg,
        borderRadius: BorderRadius.circular(32),
        border: Border.all(color: _btnBorder, width: 1.5),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          RBtn(
              width: 64,
              height: 52,
              bg: Colors.transparent,
              border: null,
              repeat: true,
              onFire: _key(c, up),
              child: const Icon(Icons.add, color: Colors.white)),
          _txt(label, size: 11),
          RBtn(
              width: 64,
              height: 52,
              bg: Colors.transparent,
              border: null,
              repeat: true,
              onFire: _key(c, down),
              child: const Icon(Icons.remove, color: Colors.white)),
        ],
      ),
    );
  }

  Widget _numKey(BuildContext c, Widget child, K k) =>
      RBtn(height: 38, onFire: _key(c, k), child: child);

  @override
  Widget build(BuildContext context) {
    final shown = <Shortcut>[
      for (final id in shortcuts)
        if (shortcutById(id) != null) shortcutById(id)!,
    ];
    final watchFree = shortcutById('watchfree')!;

    Widget numRow(List<Widget> kids) => Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Row(children: [
            for (var i = 0; i < kids.length; i++) ...[
              if (i > 0) const SizedBox(width: 12),
              Expanded(child: kids[i]),
            ],
          ]),
        );

    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: Text(client.host, style: const TextStyle(fontSize: 14)),
        actions: [
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'unpair') onUnpair();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'unpair', child: Text('Change TV / re-pair')),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
              child: Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: const Color(0xFF121212),
                  borderRadius: BorderRadius.circular(36),
                  border: Border.all(color: const Color(0xFF2A2A2A)),
                ),
                child: Column(
                  children: [
                    // INPUT + power
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        RBtn(
                            width: 84,
                            height: 40,
                            onFire: _key(context, Keys.input),
                            child: _txt('INPUT', size: 13)),
                        _round(context,
                            const Icon(Icons.power_settings_new, color: Colors.white),
                            Keys.power,
                            size: 46),
                      ],
                    ),
                    const SizedBox(height: 16),

                    // Customizable shortcut buttons (3 per row)
                    GridView.count(
                      crossAxisCount: 3,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      mainAxisSpacing: 12,
                      crossAxisSpacing: 12,
                      childAspectRatio: 2.3,
                      children: [
                        for (final s in shown)
                          RBtn(
                            bg: s.bg,
                            border: null,
                            onFire: () => _run(context, () => _fireShortcut(s)),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: _txt(s.pill, size: 14, color: s.fg)),
                            ),
                          ),
                      ],
                    ),
                    TextButton.icon(
                      onPressed: () async {
                        final res = await Navigator.push<List<String>>(
                            context,
                            MaterialPageRoute(
                                builder: (_) => ShortcutEditor(current: shortcuts)));
                        if (res != null) onShortcutsChanged(res);
                      },
                      icon: const Icon(Icons.edit, size: 16),
                      label: const Text('Edit shortcuts'),
                    ),
                    const SizedBox(height: 4),

                    // Settings / Watch Free+ / Info
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        _round(context, const Icon(Icons.settings, color: Colors.white),
                            Keys.menu),
                        RBtn(
                          circle: true,
                          width: 66,
                          height: 66,
                          border: const Color(0xFF5ED6E0),
                          borderWidth: 2.5,
                          onFire: () => _run(context, () => _fireShortcut(watchFree)),
                          child: _txt('Watch\nFree+', size: 11),
                        ),
                        _round(context, _txt('INFO'), Keys.info),
                      ],
                    ),
                    const SizedBox(height: 22),

                    // D-pad
                    DPad(onKey: (k) => _run(context, () => client.key(k))),
                    const SizedBox(height: 22),

                    // Back / Home / CC
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        _round(context, _txt('BACK', size: 11), Keys.back),
                        _round(context,
                            const Icon(Icons.home, color: Colors.white, size: 30),
                            Keys.home,
                            size: 66,
                            ring: true),
                        _round(context, _txt('CC'), Keys.cc),
                      ],
                    ),
                    const SizedBox(height: 18),

                    // VOL / PREV + mute / CH
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _rocker(context, 'VOL', Keys.volUp, Keys.volDown),
                        Column(
                          children: [
                            _round(context, _txt('PREV', size: 11), Keys.chPrev),
                            const SizedBox(height: 22),
                            _round(context,
                                const Icon(Icons.volume_off, color: Colors.white),
                                Keys.mute),
                          ],
                        ),
                        _rocker(context, 'CH', Keys.chUp, Keys.chDown),
                      ],
                    ),
                    const SizedBox(height: 22),

                    // Number pad
                    numRow([for (var n = 1; n <= 3; n++) _numKey(context, _txt('$n', size: 14), Keys.digit(n))]),
                    numRow([for (var n = 4; n <= 6; n++) _numKey(context, _txt('$n', size: 14), Keys.digit(n))]),
                    numRow([for (var n = 7; n <= 9; n++) _numKey(context, _txt('$n', size: 14), Keys.digit(n))]),
                    numRow([
                      _numKey(context, _txt('PIC', size: 12), Keys.pic),
                      _numKey(context, _txt('0', size: 14), Keys.digit(0)),
                      _numKey(context, _txt('-', size: 16), Keys.dash),
                    ]),
                    const SizedBox(height: 10),
                    const Text('VIZIO',
                        style: TextStyle(
                            color: Color(0xFF444444),
                            fontSize: 20,
                            letterSpacing: 6,
                            fontWeight: FontWeight.w300)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Shortcut editor
// ---------------------------------------------------------------------------

class ShortcutEditor extends StatefulWidget {
  final List<String> current;
  const ShortcutEditor({super.key, required this.current});
  @override
  State<ShortcutEditor> createState() => _ShortcutEditorState();
}

class _ShortcutEditorState extends State<ShortcutEditor> {
  late final List<String> _sel = List.of(widget.current);

  @override
  Widget build(BuildContext context) {
    final available = catalog.where((s) => !_sel.contains(s.id)).toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Top shortcuts'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, _sel),
              child: const Text('Save')),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Your shortcuts (press and hold to reorder)',
                style: TextStyle(fontWeight: FontWeight.bold)),
            ReorderableListView(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              onReorder: (o, n) {
                setState(() {
                  if (n > o) n -= 1;
                  final x = _sel.removeAt(o);
                  _sel.insert(n, x);
                });
              },
              children: [
                for (final id in _sel)
                  if (shortcutById(id) != null)
                    ListTile(
                      key: ValueKey(id),
                      leading: Icon(shortcutById(id)!.icon),
                      title: Text(shortcutById(id)!.label),
                      trailing: IconButton(
                        icon: const Icon(Icons.remove_circle_outline),
                        onPressed: () => setState(() => _sel.remove(id)),
                      ),
                    ),
              ],
            ),
            const SizedBox(height: 16),
            const Text('Tap to add', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final s in available)
                  ActionChip(
                    avatar: Icon(s.icon, size: 18),
                    label: Text(s.label),
                    onPressed: () => setState(() => _sel.add(s.id)),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
