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
  static const exit = K(9, 0);
  static const play = K(2, 3);
  static const pause = K(2, 2);
  static const rewind = K(2, 1);
  static const fastForward = K(2, 0);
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

  Future<bool> launchApp(int nameSpace, String appId) async {
    final r = await _put(
        '/app/launch',
        {
          'VALUE': {'NAME_SPACE': nameSpace, 'APP_ID': appId, 'MESSAGE': null}
        },
        auth: true);
    return _ok(r);
  }
}

// ---------------------------------------------------------------------------
// Shortcut catalog (edit this list to add more)
// ---------------------------------------------------------------------------

class Shortcut {
  final String id;
  final String label;
  final IconData icon;
  final K? key;
  final int? ns;
  final String? appId;
  const Shortcut(this.id, this.label, this.icon, {this.key, this.ns, this.appId});
  bool get isApp => appId != null;
}

const catalog = <Shortcut>[
  Shortcut('netflix', 'Netflix', Icons.movie, ns: 3, appId: '1'),
  Shortcut('youtube', 'YouTube', Icons.smart_display, ns: 5, appId: '1'),
  Shortcut('prime', 'Prime Video', Icons.video_library, ns: 4, appId: '4'),
  Shortcut('hulu', 'Hulu', Icons.live_tv, ns: 4, appId: '3'),
  Shortcut('disney', 'Disney+', Icons.stars, ns: 4, appId: '75'),
  Shortcut('smartcast', 'SmartCast Home', Icons.cast, key: Keys.home),
  Shortcut('input', 'Input', Icons.input, key: Keys.input),
  Shortcut('menu', 'Menu', Icons.menu, key: Keys.menu),
  Shortcut('info', 'Info', Icons.info_outline, key: Keys.info),
  Shortcut('exit', 'Exit', Icons.close, key: Keys.exit),
  Shortcut('chprev', 'Last Channel', Icons.history, key: Keys.chPrev),
  Shortcut('play', 'Play', Icons.play_arrow, key: Keys.play),
  Shortcut('pause', 'Pause', Icons.pause, key: Keys.pause),
  Shortcut('rewind', 'Rewind', Icons.fast_rewind, key: Keys.rewind),
  Shortcut('ff', 'Fast Forward', Icons.fast_forward, key: Keys.fastForward),
];

const defaultShortcuts = ['netflix', 'youtube', 'prime', 'hulu', 'disney'];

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
// Setup / pairing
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
  VizioClient? _client;
  int? _reqToken;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _host.dispose();
    _pin.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    final host = _host.text.trim();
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
            "Couldn't reach the TV at $host. Check the IP address and that your phone is on the same Wi-Fi.");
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
                  "Enter your TV's IP address (TV menu > Network > Connection Details, or your router's device list). Your phone must be on the same Wi-Fi."),
              const SizedBox(height: 16),
              TextField(
                controller: _host,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                    labelText: 'TV IP address', hintText: '192.168.1.50'),
              ),
              const SizedBox(height: 16),
              FilledButton(
                  onPressed: _busy ? null : _start,
                  child: const Text('Show PIN on TV')),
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
// Remote
// ---------------------------------------------------------------------------

class RBtn extends StatefulWidget {
  final IconData? icon;
  final String? label;
  final VoidCallback onFire;
  final bool repeat;
  final double width;
  final double height;
  final Color? color;

  const RBtn({
    super.key,
    this.icon,
    this.label,
    required this.onFire,
    this.repeat = false,
    this.width = 64,
    this.height = 56,
    this.color,
  });

  @override
  State<RBtn> createState() => _RBtnState();
}

class _RBtnState extends State<RBtn> {
  Timer? _timer;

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
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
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
      onLongPressEnd: (_) => _stop(),
      onLongPressCancel: _stop,
      child: Container(
        width: widget.width,
        height: widget.height,
        decoration: BoxDecoration(
          color: widget.color ?? cs.secondaryContainer,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Center(
          child: widget.icon != null
              ? Icon(widget.icon, color: cs.onSecondaryContainer)
              : Text(widget.label ?? '',
                  style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: cs.onSecondaryContainer)),
        ),
      ),
    );
  }
}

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

  Widget _rocker(BuildContext c, String label, K up, K down) {
    return Column(
      children: [
        RBtn(icon: Icons.add, onFire: _key(c, up), repeat: true, width: 76, height: 64),
        Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(label, style: const TextStyle(fontWeight: FontWeight.bold))),
        RBtn(icon: Icons.remove, onFire: _key(c, down), repeat: true, width: 76, height: 64),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const gap = SizedBox(height: 20);

    final chips = <Widget>[
      for (final id in shortcuts)
        if (shortcutById(id) != null)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ActionChip(
              avatar: Icon(shortcutById(id)!.icon, size: 18),
              label: Text(shortcutById(id)!.label),
              onPressed: () {
                final s = shortcutById(id)!;
                HapticFeedback.lightImpact();
                _run(context, () =>
                    s.isApp ? client.launchApp(s.ns!, s.appId!) : client.key(s.key!));
              },
            ),
          ),
      ActionChip(
        avatar: const Icon(Icons.edit, size: 18),
        label: const Text('Edit'),
        onPressed: () async {
          final res = await Navigator.push<List<String>>(
              context,
              MaterialPageRoute(
                  builder: (_) => ShortcutEditor(current: shortcuts)));
          if (res != null) onShortcutsChanged(res);
        },
      ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: Text(client.host),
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
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              SizedBox(
                height: 48,
                child: ListView(scrollDirection: Axis.horizontal, children: chips),
              ),
              gap,
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  RBtn(
                      icon: Icons.power_settings_new,
                      onFire: _key(context, Keys.power),
                      color: cs.errorContainer,
                      width: 88),
                  RBtn(icon: Icons.volume_off, onFire: _key(context, Keys.mute), width: 88),
                  RBtn(icon: Icons.input, onFire: _key(context, Keys.input), width: 88),
                ],
              ),
              gap,
              RBtn(icon: Icons.keyboard_arrow_up, onFire: _key(context, Keys.up), width: 84, height: 64),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  RBtn(icon: Icons.keyboard_arrow_left, onFire: _key(context, Keys.left), width: 84, height: 64),
                  const SizedBox(width: 8),
                  RBtn(
                      label: 'OK',
                      onFire: _key(context, Keys.ok),
                      color: cs.primaryContainer,
                      width: 84,
                      height: 64),
                  const SizedBox(width: 8),
                  RBtn(icon: Icons.keyboard_arrow_right, onFire: _key(context, Keys.right), width: 84, height: 64),
                ],
              ),
              const SizedBox(height: 8),
              RBtn(icon: Icons.keyboard_arrow_down, onFire: _key(context, Keys.down), width: 84, height: 64),
              gap,
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  RBtn(icon: Icons.arrow_back, onFire: _key(context, Keys.back), width: 88),
                  RBtn(icon: Icons.home, onFire: _key(context, Keys.home), width: 88),
                  RBtn(icon: Icons.menu, onFire: _key(context, Keys.menu), width: 88),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  RBtn(label: 'INFO', onFire: _key(context, Keys.info), width: 88),
                  RBtn(label: 'EXIT', onFire: _key(context, Keys.exit), width: 88),
                  RBtn(label: 'LAST', onFire: _key(context, Keys.chPrev), width: 88),
                ],
              ),
              gap,
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  RBtn(icon: Icons.fast_rewind, onFire: _key(context, Keys.rewind), width: 68),
                  RBtn(icon: Icons.play_arrow, onFire: _key(context, Keys.play), width: 68),
                  RBtn(icon: Icons.pause, onFire: _key(context, Keys.pause), width: 68),
                  RBtn(icon: Icons.fast_forward, onFire: _key(context, Keys.fastForward), width: 68),
                ],
              ),
              gap,
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _rocker(context, 'VOL', Keys.volUp, Keys.volDown),
                  _rocker(context, 'CH', Keys.chUp, Keys.chDown),
                ],
              ),
              const SizedBox(height: 24),
            ],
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
