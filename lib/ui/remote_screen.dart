import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:image_picker/image_picker.dart';

import '../data/nightscout.dart';
import '../logic/bolus_calc.dart';
import '../logic/device_lock.dart';
import '../logic/glucose.dart';
import '../logic/insulin_safety.dart';
import '../logic/otp.dart';
import '../logic/profile.dart';
import '../logic/qr.dart';
import '../plus.dart';
import '../state/app_state.dart';
import '../state/settings.dart';
import 'bolus_calc_view.dart';
import 'common.dart';

/// Kept in the phone's secure storage (Keychain / Android keystore).
class RemoteSecrets {
  static const _s = FlutterSecureStorage();
  static Future<String?> read(String k) async {
    try {
      return await _s.read(key: k);
    } catch (_) {
      return null;
    }
  }

  static Future<void> write(String k, String? v) async {
    try {
      if (v == null || v.isEmpty) {
        await _s.delete(key: k);
      } else {
        await _s.write(key: k, value: v);
      }
    } catch (_) {}
  }

  static const otpUrl = 'gm_otp_url';
  static const apiSecret = 'gm_cmd_secret';
  static const cmdUrl = 'gm_cmd_url';
  static const cmdSecret = 'gm_cmd_url_secret';
}

/// Loop remote control (Monitor Glucose Plus): overrides, carbs and boluses,
/// sent through Nightscout or your own server with Apple's push service. No
/// Apple keys here: the site has them. Loop's device token comes from the
/// profile; carbs and boluses need Loop's one-time password (its QR code,
/// read once).
const Color _kOn = Color(0xFF2E9E4F); // an override is running
const Color kOverrideOn = _kOn;

/// The override running now: from Loop's latest status upload (every 5
/// minutes), or else from the override treatments. Null when none runs.
({String name, DateTime? end})? activeOverride() {
  final d = app.device;
  if (d != null && d.overrideSeen) {
    return d.overrideActive ? (name: d.overrideName, end: d.overrideEnd) : null;
  }
  Treatment? last;
  final list = app.treatments.where((t) => t.type == 'Temporary Override').toList()..sort((a, b) => a.t.compareTo(b.t));
  for (final t in list) {
    last = t;
  }
  if (last == null) return null;
  if ((last.duration ?? 0) <= 0 && !last.indefinite) return null;
  final end = last.indefinite ? null : last.t.add(Duration(seconds: ((last.duration ?? 0) * 60).round()));
  if (end != null && end.isBefore(DateTime.now())) return null;
  return (name: last.reason, end: end);
}

/// Loop's own Pre-meal cannot be started by a remote command: a Loop override
/// preset named "Pre-meal" (or Premeal) is used for the quick start.
bool isPremealPreset(OverridePreset p) => p.name.toLowerCase().replaceAll(RegExp(r'[^a-z]'), '').contains('premeal');

String _presetLabel(ProfileDoc? loop, String name) {
  for (final p in loop?.presets ?? const <OverridePreset>[]) {
    if (p.name == name) return p.label;
  }
  return name;
}

class RemoteScreen extends StatefulWidget {
  /// Carbs to start with, and what was eaten (from a meal on the Food screen).
  final double? carbs;
  final String? mealNote;
  /// Absorption time of the meal (hours), from its foods.
  final double? absorption;
  /// Insulin to give with the carbs, and a bolus on its own (from a meal plan).
  final double? carbInsulin;
  final double? bolus;
  /// Called after carbs (true) or a bolus (false) were sent successfully.
  final void Function(bool carbs)? onSent;
  /// The card to open first: override, carbs, bolus or settings.
  final String? section;
  /// The Overrides tab of Monitor Glucose Plus: only the overrides, no page around it.
  final bool overridesTab;
  const RemoteScreen({super.key, this.carbs, this.mealNote, this.absorption, this.carbInsulin, this.bolus, this.onSent, this.section, this.overridesTab = false});
  @override
  State<RemoteScreen> createState() => _RemoteScreenState();
}

class _RemoteScreenState extends State<RemoteScreen> {
  Totp? _totp;
  String? _savedSecret; // API secret remembered on this phone
  String? _cmdUrl; // another site for commands ('' = the connected site)
  String? _cmdSecret;
  late double _carbs = widget.carbs?.roundToDouble() ?? 20;
  late double _absorption = widget.absorption ?? 3;
  int _carbsAgo = 0; // minutes
  late double _bolus = widget.bolus ?? 0.5;
  late bool _bolusEdited = widget.bolus != null; // false: the calculator's suggestion
  late double _carbInsulin = widget.carbInsulin ?? 0;
  late bool _carbInsulinEdited = widget.carbInsulin != null;
  bool _sending = false;
  Timer? _tick;
  // The section shown under the cards: override, carbs, bolus or settings.
  late String? _section = widget.section ?? (widget.carbs != null ? 'carbs' : (widget.bolus != null && widget.carbs == null ? 'bolus' : null));

  @override
  void initState() {
    super.initState();
    _loadSecrets();
    var n = 0;
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      n++;
      // The tab only shows minutes left: redraw every 30 s.
      if (mounted && (widget.overridesTab ? n % 30 == 0 : _totp != null)) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _loadSecrets() async {
    final otp = await RemoteSecrets.read(RemoteSecrets.otpUrl);
    final sec = await RemoteSecrets.read(RemoteSecrets.apiSecret);
    final url = await RemoteSecrets.read(RemoteSecrets.cmdUrl);
    final usec = await RemoteSecrets.read(RemoteSecrets.cmdSecret);
    if (!mounted) return;
    setState(() {
      _totp = otp == null ? null : Totp.parse(otp);
      _savedSecret = sec;
      _cmdUrl = url ?? '';
      _cmdSecret = usec;
    });
  }

  Settings get s => app.settings;
  double get _maxBolus => s.number('remoteMaxBolus');
  double get _maxCarbs => s.number('remoteMaxCarbs');

  ProfileDoc? get _loop {
    for (final p in app.profiles) {
      if (p.isLoop) return p;
    }
    return null;
  }

  bool get _otherSite => (_cmdUrl ?? '').isNotEmpty;

  NightscoutClient get _client => _otherSite ? NightscoutClient(_cmdUrl!, _cmdSecret ?? '', true) : app.client;

  String get _siteName => _otherSite ? Uri.tryParse(_cmdUrl!)?.host ?? _cmdUrl! : (Uri.tryParse(NightscoutClient.normalize(s.str('nsUrl')))?.host ?? 'your site');

  /// The API secret to send with: the app's own (connected with the secret),
  /// the one remembered here, or asked now.
  Future<String?> _secret() async {
    if (_otherSite) return _cmdSecret ?? '';
    if (s.flag('apiSecret')) return '';
    if (_savedSecret != null && _savedSecret!.isNotEmpty) return _savedSecret;
    final ctl = TextEditingController();
    var remember = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, set) => AlertDialog(
          title: const Text('API secret'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Sending commands through $_siteName needs its API secret.', style: const TextStyle(color: kMuted, fontSize: 13)),
            const SizedBox(height: 10),
            TextField(controller: ctl, obscureText: true, autofocus: true, decoration: const InputDecoration(labelText: 'API secret')),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: remember,
              onChanged: (v) => set(() => remember = v ?? true),
              title: const Text('Remember on this phone (secure storage)'),
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('OK')),
          ],
        ),
      ),
    );
    if (ok != true || ctl.text.isEmpty) return null;
    if (remember) {
      await RemoteSecrets.write(RemoteSecrets.apiSecret, ctl.text);
      _savedSecret = ctl.text;
    }
    return ctl.text;
  }

  /// Loop's one-time password: worked out from its QR code, or typed.
  Future<String?> _otp() async {
    final t = _totp;
    if (t != null) {
      // A code about to change may be refused: wait for the next one.
      if (t.secondsLeft() <= 2) await Future.delayed(Duration(seconds: t.secondsLeft() + 1));
      return t.code();
    }
    final ctl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('One-time password'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Type the 6-digit code shown in Loop › Settings › Services › Nightscout › One-Time Password. '
              'Or set up the QR code once (gear button) and it is filled in for you.', style: TextStyle(color: kMuted, fontSize: 13)),
          TextField(
            controller: ctl,
            autofocus: true,
            keyboardType: TextInputType.number,
            maxLength: 8,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(labelText: 'Code'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('OK')),
        ],
      ),
    );
    return ok == true && ctl.text.length >= 6 ? ctl.text : null;
  }

  Future<bool> _confirm(String title, String body, {bool danger = false}) async {
    var armed = !danger;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(builder: (c, set) {
        if (!armed) {
          // A bolus can only be confirmed after 2 seconds (no double tap by mistake).
          Future.delayed(const Duration(seconds: 2), () {
            if (c.mounted) set(() => armed = true);
          });
        }
        return AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
            FilledButton(onPressed: armed ? () => Navigator.pop(c, true) : null, child: const Text('Send to Loop')),
          ],
        );
      }),
    );
    return ok == true;
  }

  /// Wake Loop: the site sends Loop the heartbeat push, Loop fetches the newest
  /// reading and loops (Loop builds with the heartbeat change).
  Widget _wakeButton() {
    final lt = app.device?.loopTime;
    final age = lt == null ? null : DateTime.now().difference(lt);
    final late = age != null && age.inMinutes >= 8;
    final sub = age == null ? 'Last loop: unknown' : 'Last loop ${fmtAge(age)} ago';
    return Material(
      color: late ? kAmber.withValues(alpha: 0.18) : kCard,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: _sending ? null : _wake,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(children: [
            Icon(Icons.bolt, size: 34, color: late ? kAmber : kAccent),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('Wake Loop now', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                Text('$sub · Loop fetches the newest glucose and loops', style: TextStyle(color: late ? kAmber : kMuted, fontSize: 12.5)),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Future<void> _wake() async {
    final ok = await _send({'eventType': 'Wake Loop'});
    if (ok) _snack('Wake sent. Loop should loop within a minute when it has a new reading (it waits if its last loop is under 4 minutes old).', long: true);
  }

  /// Sends one command. True when the site accepted it.
  Future<bool> _send(Map<String, dynamic> body, {String? secret}) async {
    secret ??= await _secret();
    if (secret == null) return false;
    setState(() => _sending = true);
    var ok = false;
    try {
      await _client.sendLoopCommand({
        ...body,
        'enteredBy': s.str('remoteName').isEmpty ? kAppName : s.str('remoteName'),
        'created_at': body['created_at'] ?? DateTime.now().toUtc().toIso8601String(),
      }, secret: secret.isEmpty ? null : secret);
      ok = true;
      // Look for Loop's upload a little later.
      Future.delayed(const Duration(seconds: 25), () => app.refresh(full: true));
      Future.delayed(const Duration(seconds: 70), () => app.refresh(full: true));
    } catch (e) {
      if (e.toString().contains('API secret') && !_otherSite) {
        await RemoteSecrets.write(RemoteSecrets.apiSecret, null);
        _savedSecret = null;
      }
      _snack('Not sent: $e', long: true);
    }
    if (mounted) setState(() => _sending = false);
    return ok;
  }

  /// Insulin safety: refused below the low limit; warnings to confirm.
  Future<bool> _safetyOk(double insulin) async {
    if (insulin <= 0) return true;
    final r = insulinSafety(
      latest: app.latest,
      device: app.device,
      lowMg: s.number('safeLowMg'),
      cautionMg: s.number('safeCautionMg'),
      mmol: app.mmol,
    );
    if (!mounted) return false;
    if (r.block != null) {
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          icon: const Icon(Icons.block, color: kRed, size: 36),
          title: const Text('No insulin now'),
          content: Text('${r.block!}\n\nThe limit is in Remote control › Settings › Insulin safety.'),
          actions: [FilledButton(onPressed: () => Navigator.pop(c), child: const Text('OK'))],
        ),
      );
      return false;
    }
    if (r.warnings.isEmpty) return true;
    var armed = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(builder: (c, set) {
        if (!armed) {
          Future.delayed(const Duration(seconds: 3), () {
            if (c.mounted) set(() => armed = true);
          });
        }
        return AlertDialog(
          icon: const Icon(Icons.warning_amber_rounded, color: kAmber, size: 36),
          title: Text('Check before giving ${fmtU(insulin)} U'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            for (final w in r.warnings) Padding(padding: const EdgeInsets.only(bottom: 6), child: Text('• $w')),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
            FilledButton(onPressed: armed ? () => Navigator.pop(c, true) : null, child: const Text('Send anyway')),
          ],
        );
      }),
    );
    return ok == true;
  }

  /// The phone's lock (PIN / Face ID / fingerprint) before anything goes to Loop.
  Future<bool> _unlock(String what) async {
    final err = await confirmDeviceLock('Send to Loop: $what');
    if (err != null) _snack(err, long: true);
    return err == null;
  }

  Future<void> _sent(String title, List<String> lines) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.check_circle, color: kGreen, size: 36),
        title: Text(title),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final l in lines) Padding(padding: const EdgeInsets.only(bottom: 4), child: Text(l, style: const TextStyle(fontSize: 15))),
          const SizedBox(height: 8),
          const Text('Loop shows its own notification on the Loop phone. The entry appears here within a minute or two.',
              style: TextStyle(color: kMuted, fontSize: 12)),
        ]),
        actions: [FilledButton(onPressed: () => Navigator.pop(c), child: const Text('OK'))],
      ),
    );
  }

  /// A fresh one-time code, different from [used] (Loop accepts each code once).
  Future<String?> _nextOtp(String? used) async {
    final t = _totp;
    if (t != null && used != null && t.code() == used) {
      _snack('Waiting ${t.secondsLeft()} s for the next one-time code…');
      await Future.delayed(Duration(seconds: t.secondsLeft() + 1));
    }
    return _otp();
  }

  void _snack(String m, {bool long = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), duration: Duration(seconds: long ? 8 : 4)));
  }

  // ------------------------------------------------------------ commands

  Future<void> _override(OverridePreset p) async {
    final choices = <(String, int?)>[
      if (p.durationMin != null) ('As set in Loop (${_mins(p.durationMin!)})', p.durationMin) else ('Until cancelled (as set)', null),
      ('30 min', 30),
      ('1 hour', 60),
      ('2 hours', 120),
      ('3 hours', 180),
      if (p.durationMin != null) ('Until cancelled', 0),
    ];
    final pick = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: kCard,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(p.label, style: const TextStyle(fontWeight: FontWeight.w600)), subtitle: Text(_presetInfo(p))),
          for (var i = 0; i < choices.length; i++) ListTile(title: Text(choices[i].$1), onTap: () => Navigator.pop(c, i)),
        ]),
      ),
    );
    if (pick == null) return;
    final dur = choices[pick].$2;
    if (!await _confirm('Start override?', '${p.label}\n${choices[pick].$1}')) return;
    if (!await _unlock('override ${p.label}')) return;
    if (await _send({
      'eventType': 'Temporary Override',
      'reason': p.name,
      'reasonDisplay': p.label,
      if (dur != null && dur > 0) 'duration': dur,
    })) {
      await _sent('Override sent', ['${p.label}', choices[pick].$1]);
    }
  }

  /// One more hour: the same preset again, for what was left plus 60 minutes.
  Future<void> _extend(({String name, DateTime? end}) a, OverridePreset? p) async {
    if (a.end == null) return;
    final left = a.end!.difference(DateTime.now()).inMinutes.clamp(0, 24 * 60);
    final mins = left + 60;
    final label = p?.label ?? (a.name.isEmpty ? 'Override' : a.name);
    final until = fmtClock(DateTime.now().add(Duration(minutes: mins)), s.flag('time24'));
    if (!await _confirm('Extend by 1 hour?', '$label\nUntil $until')) return;
    if (!await _unlock('extend $label')) return;
    if (await _send({
      'eventType': 'Temporary Override',
      'reason': a.name,
      'reasonDisplay': label,
      'duration': mins,
    })) {
      await _sent('Override sent', [label, 'Until $until']);
    }
  }

  Future<void> _cancelOverride() async {
    if (!await _confirm('Cancel the override?', 'Loop goes back to its normal settings.')) return;
    if (!await _unlock('cancel the override')) return;
    if (await _send({'eventType': 'Temporary Override Cancel'})) await _sent('Cancel sent', ['Override cancelled']);
  }

  Future<void> _sendCarbs(double insulin) async {
    if (_carbs > _maxCarbs) return _snack('More than your limit of ${_maxCarbs.round()} g (gear button)');
    final limit = _bolusLimit;
    if (insulin > limit + 0.0001) return _snack('More than the bolus limit of ${fmtU(limit)} U');
    if (!await _safetyOk(insulin)) return;
    final when = _carbsAgo == 0 ? 'now' : '$_carbsAgo min ago';
    final what = '${_carbs.round()} g${insulin > 0 ? ' + ${fmtU(insulin)} U' : ''}';
    if (!await _confirm(insulin > 0 ? 'Send carbs and bolus to Loop?' : 'Send carbs to Loop?',
        '${_carbs.round()} g, absorption ${fmtU(_absorption)} h, eaten $when'
        '${insulin > 0 ? '\nBolus ${fmtU(insulin)} U\n\nLoop checks the bolus against its own limits before giving it.' : ''}',
        danger: insulin > 0)) {
      return;
    }
    if (!await _unlock(what)) return;
    final secret = await _secret();
    if (secret == null) return;
    final otp = await _otp();
    if (otp == null) return;
    final carbsTime = DateTime.now().subtract(Duration(minutes: _carbsAgo));
    final before = _seen();
    final sentAt = DateTime.now();
    final carbsOk = await _send({
      'eventType': 'Remote Carbs Entry',
      'remoteCarbs': _carbs.round(),
      'remoteAbsorption': _absorption,
      'otp': otp,
      'created_at': carbsTime.toUtc().toIso8601String(),
    }, secret: secret);
    if (!carbsOk) return;
    double? bolusSent;
    String? bolusProblem;
    if (insulin > 0) {
      final otp2 = await _nextOtp(otp);
      if (otp2 == null) {
        bolusProblem = 'Bolus NOT sent (no one-time code)';
      } else if (await _send({'eventType': 'Remote Bolus Entry', 'remoteBolus': insulin, 'otp': otp2}, secret: secret)) {
        bolusSent = insulin;
      } else {
        bolusProblem = 'Bolus NOT sent (see the message)';
      }
    }
    setState(() => _carbInsulinEdited = false);
    // Wait for Loop's answer: its carb entry (and bolus) on the site, or its error.
    final r = await _watchLoop(sentAt: sentAt, before: before, carbs: _carbs.round().toDouble(), carbsTime: carbsTime, bolus: bolusSent, extra: bolusProblem);
    if (r == _LoopAnswer.received || r == _LoopAnswer.anyway) {
      if (widget.mealNote != null && !app.meal.isEmpty) {
        // What was eaten, kept on the site for later analysis (Loop records only the carbs).
        final m = app.meal;
        try {
          await app.postTreatment({
            'eventType': 'Note',
            'created_at': carbsTime.toUtc().toIso8601String(),
            'enteredBy': 'Monitor Glucose Plus',
            'notes': 'Meal: ${widget.mealNote}',
            'foods': m.toFoodsJson(),
            // Not top-level "carbs": Loop already records the carbs of this meal.
            'nutrition': m.total.toJson(),
          });
        } catch (_) {}
        m.items.clear();
        app.mealChanged();
      }
      widget.onSent?.call(true);
    }
  }

  /// Treatments already on the site (so an older identical entry is not taken for Loop's answer).
  Set<String> _seen() => {for (final t in app.treatments) '${t.t.millisecondsSinceEpoch}|${t.type}|${t.carbs}|${t.insulin}|${t.notes.hashCode}'};

  Future<_LoopAnswer> _watchLoop({
    required DateTime sentAt,
    required Set<String> before,
    double? carbs,
    DateTime? carbsTime,
    double? bolus,
    String? extra,
  }) async {
    if (!mounted) return _LoopAnswer.unknown;
    final r = await showDialog<_LoopAnswer>(
      context: context,
      barrierDismissible: false,
      builder: (c) => _LoopWatchDialog(sentAt: sentAt, before: before, carbs: carbs, carbsTime: carbsTime, bolus: bolus, extra: extra),
    );
    return r ?? _LoopAnswer.unknown;
  }

  double get _bolusLimit {
    final loopMax = _loop?.maxBolus;
    return loopMax == null ? _maxBolus : math.min(_maxBolus, loopMax);
  }

  Future<void> _sendBolus(double bolus) async {
    final limit = _bolusLimit;
    if (bolus <= 0) return _snack('Nothing to send: the bolus is 0 U');
    if (bolus > limit + 0.0001) return _snack('More than the limit of ${fmtU(limit)} U');
    if (!await _safetyOk(bolus)) return;
    if (!await _confirm('Send a bolus to Loop?', '${fmtU(bolus)} U\n\nLoop checks it against its own limits before giving it.', danger: true)) return;
    if (!await _unlock('${fmtU(bolus)} U bolus')) return;
    final otp = await _otp();
    if (otp == null) return;
    final before = _seen();
    final sentAt = DateTime.now();
    if (await _send({'eventType': 'Remote Bolus Entry', 'remoteBolus': bolus, 'otp': otp})) {
      setState(() => _bolusEdited = false);
      final r = await _watchLoop(sentAt: sentAt, before: before, bolus: bolus);
      if (r == _LoopAnswer.received || r == _LoopAnswer.anyway) widget.onSent?.call(false);
    }
  }

  // ------------------------------------------------------------ settings

  Future<void> _setupOtp() async {
    final how = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: kCard,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const ListTile(
            title: Text('Loop\'s one-time password', style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text('On the Loop phone: Settings › Services › Nightscout › One-Time Password shows a QR code.'),
          ),
          ListTile(leading: const Icon(Icons.photo_camera_outlined), title: const Text('Take a photo of the QR code'), onTap: () => Navigator.pop(c, 'camera')),
          ListTile(leading: const Icon(Icons.image_outlined), title: const Text('Choose a screenshot of it'), onTap: () => Navigator.pop(c, 'gallery')),
          ListTile(leading: const Icon(Icons.paste), title: const Text('Paste the otpauth:// link'), onTap: () => Navigator.pop(c, 'paste')),
          if (_totp != null)
            ListTile(leading: const Icon(Icons.delete_outline), title: const Text('Remove it from this phone'), onTap: () => Navigator.pop(c, 'remove')),
        ]),
      ),
    );
    if (how == null) return;
    String? url;
    if (how == 'remove') {
      await RemoteSecrets.write(RemoteSecrets.otpUrl, null);
      setState(() => _totp = null);
      return;
    } else if (how == 'paste') {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      url = data?.text;
    } else {
      try {
        final f = await ImagePicker().pickImage(source: how == 'camera' ? ImageSource.camera : ImageSource.gallery, maxWidth: 2000);
        if (f == null) return;
        url = readQr(await f.readAsBytes());
        if (url == null) return _snack('No QR code found in this picture. Try closer, straight on, or a screenshot.', long: true);
      } catch (e) {
        return _snack('Could not open the picture: $e', long: true);
      }
    }
    final t = url == null ? null : Totp.parse(url);
    if (t == null) return _snack('This is not Loop\'s one-time password (an otpauth://totp link).', long: true);
    await RemoteSecrets.write(RemoteSecrets.otpUrl, url!.trim());
    setState(() => _totp = t);
    _snack('One-time password saved. Check that the code here matches the one in Loop.');
  }

  Future<void> _settings() async {
    final urlCtl = TextEditingController(text: _cmdUrl ?? '');
    final secCtl = TextEditingController(text: _cmdSecret ?? '');
    final nameCtl = TextEditingController(text: s.str('remoteName'));
    await showModalBottomSheet(
      context: context,
      backgroundColor: kCard,
      isScrollControlled: true,
      builder: (c) => StatefulBuilder(builder: (c, set) {
        void change(void Function(Settings x) f) {
          app.change(f);
          set(() {});
        }

        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + MediaQuery.of(c).viewInsets.bottom),
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const Text('Remote control settings', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                _fold('Limits', '${fmtU(s.number('remoteMaxBolus'))} U · ${s.number('remoteMaxCarbs').round()} g', [
                StepRow(
                  label: 'Largest bolus allowed',
                  hint: 'Here, before Loop checks its own maximum',
                  value: '${fmtU(s.number('remoteMaxBolus'))} U',
                  onMinus: () => change((x) => x.set('remoteMaxBolus', ((x.number('remoteMaxBolus') - 0.5).clamp(0.5, 30.0) * 100).round() / 100)),
                  onPlus: () => change((x) => x.set('remoteMaxBolus', ((x.number('remoteMaxBolus') + 0.5).clamp(0.5, 30.0) * 100).round() / 100)),
                  onTyped: (v) => change((x) => x.set('remoteMaxBolus', (v.clamp(0.5, 30.0) * 20).round() / 20)),
                ),
                StepRow(
                  label: 'Most carbs allowed',
                  value: '${s.number('remoteMaxCarbs').round()} g',
                  onMinus: () => change((x) => x.set('remoteMaxCarbs', (x.number('remoteMaxCarbs') - 10).clamp(10.0, 250.0))),
                  onPlus: () => change((x) => x.set('remoteMaxCarbs', (x.number('remoteMaxCarbs') + 10).clamp(10.0, 250.0))),
                  onTyped: (v) => change((x) => x.set('remoteMaxCarbs', v.roundToDouble().clamp(10.0, 250.0))),
                ),
                ]),
                _fold('Insulin safety', 'None below ${fmtBg(s.number('safeLowMg'), app.mmol)} · warn below ${fmtBg(s.number('safeCautionMg'), app.mmol)}', [
                StepRow(
                  label: 'No insulin below',
                  hint: 'Sending insulin is refused under this glucose',
                  value: fmtBg(s.number('safeLowMg'), app.mmol),
                  onMinus: () => change((x) => x.set('safeLowMg', (x.number('safeLowMg') - (app.mmol ? mgPerMmol / 10 : 1)).clamp(54.0, 126.0))),
                  onPlus: () => change((x) => x.set('safeLowMg', (x.number('safeLowMg') + (app.mmol ? mgPerMmol / 10 : 1)).clamp(54.0, 126.0))),
                  onTyped: (v) => change((x) => x.set('safeLowMg', (app.mmol ? v * mgPerMmol : v).clamp(54.0, 126.0))),
                ),
                StepRow(
                  label: 'Warn below',
                  hint: 'Also when falling fast or when Loop predicts a low',
                  value: fmtBg(s.number('safeCautionMg'), app.mmol),
                  onMinus: () => change((x) => x.set('safeCautionMg', (x.number('safeCautionMg') - (app.mmol ? mgPerMmol / 10 : 1)).clamp(54.0, 180.0))),
                  onPlus: () => change((x) => x.set('safeCautionMg', (x.number('safeCautionMg') + (app.mmol ? mgPerMmol / 10 : 1)).clamp(54.0, 180.0))),
                  onTyped: (v) => change((x) => x.set('safeCautionMg', (app.mmol ? v * mgPerMmol : v).clamp(54.0, 180.0))),
                ),
                ]),
                _fold('Reminder to give insulin', s.flag('bolusRemindOn') ? 'On · ${fmtBg(s.number('bolusRemindMg'), app.mmol)} for ${s.integer('bolusRemindMin')} min' : 'Off', [
                SwitchRow(
                  label: 'Ring when glucose stays high',
                  hint: 'You still send the insulin yourself',
                  value: s.flag('bolusRemindOn'),
                  onChanged: (v) => change((x) => x.set('bolusRemindOn', v)),
                ),
                if (s.flag('bolusRemindOn')) ...[
                  StepRow(
                    label: 'At or above',
                    value: fmtBg(s.number('bolusRemindMg'), app.mmol),
                    onMinus: () => change((x) => x.set('bolusRemindMg', (x.number('bolusRemindMg') - (app.mmol ? mgPerMmol / 2 : 10)).clamp(110.0, 400.0))),
                    onPlus: () => change((x) => x.set('bolusRemindMg', (x.number('bolusRemindMg') + (app.mmol ? mgPerMmol / 2 : 10)).clamp(110.0, 400.0))),
                    onTyped: (v) => change((x) => x.set('bolusRemindMg', (app.mmol ? v * mgPerMmol : v).clamp(110.0, 400.0))),
                  ),
                  StepRow(
                    label: 'For at least',
                    value: '${s.integer('bolusRemindMin')} min',
                    onMinus: () => change((x) => x.set('bolusRemindMin', (x.integer('bolusRemindMin') - 5).clamp(5, 180))),
                    onPlus: () => change((x) => x.set('bolusRemindMin', (x.integer('bolusRemindMin') + 5).clamp(5, 180))),
                    onTyped: (v) => change((x) => x.set('bolusRemindMin', v.round().clamp(5, 180))),
                  ),
                  StepRow(
                    label: 'Not if a bolus in the last',
                    value: '${s.integer('bolusRemindQuietH')} h',
                    onMinus: () => change((x) => x.set('bolusRemindQuietH', (x.integer('bolusRemindQuietH') - 1).clamp(0, 6))),
                    onPlus: () => change((x) => x.set('bolusRemindQuietH', (x.integer('bolusRemindQuietH') + 1).clamp(0, 6))),
                    onTyped: (v) => change((x) => x.set('bolusRemindQuietH', v.round().clamp(0, 6))),
                    last: true,
                  ),
                ],
                ]),
                _fold('Name and command site', (_cmdUrl ?? '').isEmpty ? 'Through the site this app shows' : 'Through $_cmdUrl', [
                TextField(
                  controller: nameCtl,
                  decoration: const InputDecoration(labelText: 'Your name (shown in Loop)', hintText: kAppName),
                  onChanged: (v) => app.change((x) => x.set('remoteName', v.trim())),
                ),
                const SizedBox(height: 16),
                const Text('Send commands through', style: TextStyle(color: kMuted, fontSize: 13)),
                const Text('Empty: the site this app shows (Nightscout or your server). Or another Nightscout, with its API secret.',
                    style: TextStyle(color: kMuted, fontSize: 12)),
                TextField(controller: urlCtl, decoration: const InputDecoration(labelText: 'Other site address (optional)', hintText: 'https://…')),
                TextField(controller: secCtl, obscureText: true, decoration: const InputDecoration(labelText: 'Its API secret')),
                const SizedBox(height: 8),
                ]),
                FilledButton(
                  onPressed: () async {
                    final u = urlCtl.text.trim();
                    await RemoteSecrets.write(RemoteSecrets.cmdUrl, u.isEmpty ? null : u);
                    await RemoteSecrets.write(RemoteSecrets.cmdSecret, u.isEmpty ? null : secCtl.text);
                    setState(() {
                      _cmdUrl = u;
                      _cmdSecret = u.isEmpty ? null : secCtl.text;
                    });
                    if (c.mounted) Navigator.pop(c);
                  },
                  child: const Text('Save'),
                ),
                if (_savedSecret != null)
                  TextButton(
                    onPressed: () async {
                      await RemoteSecrets.write(RemoteSecrets.apiSecret, null);
                      setState(() => _savedSecret = null);
                      set(() {});
                    },
                    child: const Text('Forget the API secret saved on this phone'),
                  ),
              ]),
            ),
          ),
        );
      }),
    );
  }

  /// A part of the settings that opens when tapped (less scrolling).
  Widget _fold(String title, String summary, List<Widget> children) => ExpansionTile(
        title: Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
        subtitle: Text(summary, style: const TextStyle(color: kMuted, fontSize: 12)),
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: 8),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        shape: const Border(),
        collapsedShape: const Border(),
        children: children,
      );

  // ------------------------------------------------------------ view

  static String _mins(int m) => m % 60 == 0 ? '${m ~/ 60} h' : (m > 60 ? '${m ~/ 60} h ${m % 60} min' : '$m min');

  String _presetInfo(OverridePreset p) {
    final parts = <String>[
      if (p.scale != null && (p.scale! - 1).abs() > 0.001) 'insulin ${(p.scale! * 100).round()}%',
      if (p.targetLo != null) 'target ${fmtBg(p.targetLo!, app.mmol)}–${fmtBg(p.targetHi ?? p.targetLo!, app.mmol)}',
      p.durationMin == null ? 'until cancelled' : _mins(p.durationMin!),
    ];
    return parts.join(' · ');
  }

  /// The override running now: from Loop's latest status upload (every 5
  /// minutes), or else from the override treatments.
  ({String name, DateTime? end})? get _activeOverride => activeOverride();

  Widget _calcTile(BolusCalc c) => Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(bottom: 6),
          title: Text('Calculation: ${fmtU(c.total)} U', style: const TextStyle(fontSize: 13, color: kAccent)),
          children: [BolusSummary(c)],
        ),
      );

  Widget _card(String title, List<Widget> children) => Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(14), border: Border.all(color: kBorder)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          ...children,
        ]),
      );

  Widget _check(bool ok, String text, {VoidCallback? fix, String fixLabel = 'Set up'}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(children: [
          Icon(ok ? Icons.check_circle : Icons.error_outline, size: 18, color: ok ? kGreen : kAmber),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
          if (fix != null) TextButton(onPressed: fix, child: Text(fixLabel)),
        ]),
      );

  // ------------------------------------------------------------ Overrides tab

  Widget _overridesTabView() => ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final loop = _loop;
          final active = _activeOverride;
          final t24 = s.flag('time24');
          final l = app.latest;
          final presets = loop?.presets ?? const <OverridePreset>[];
          OverridePreset? find(String name) {
            for (final p in presets) {
              if (p.name == name) return p;
            }
            return null;
          }

          final premeal = presets.where(isPremealPreset).firstOrNull;
          final others = presets.where((p) => p != premeal).toList();
          final hasSecret = _otherSite ? (_cmdSecret ?? '').isNotEmpty : (s.flag('apiSecret') || (_savedSecret ?? '').isNotEmpty);
          final running = active == null ? null : find(active.name);

          Widget presetRow(OverridePreset p, {bool last = false}) {
            final on = active != null && active.name == p.name;
            return RowBox(
              last: last,
              child: Row(children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(p.label, style: TextStyle(fontSize: 16, fontWeight: on ? FontWeight.w700 : FontWeight.w500, color: on ? _kOn : null)),
                    Text(_presetInfo(p), style: const TextStyle(color: kMuted, fontSize: 12)),
                  ]),
                ),
                if (on)
                  const Padding(padding: EdgeInsets.symmetric(horizontal: 8), child: Text('Running', style: TextStyle(color: _kOn, fontWeight: FontWeight.w600)))
                else
                  FilledButton(onPressed: () => _override(p), child: const Text('Start')),
              ]),
            );
          }

          return AbsorbPointer(
            absorbing: _sending,
            child: ListView(padding: const EdgeInsets.fromLTRB(16, 12, 16, 32), children: [
              Row(children: [
                const Expanded(child: Text('Overrides', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w600))),
                if (l != null)
                  Text('${fmtBg(l.mg, app.mmol)} ${arrowText(l.direction)}', style: kMono.copyWith(color: app.colorFor(l.mg), fontSize: 16)),
                const SettingsGear(),
              ]),
              const SizedBox(height: 10),
              if (loop?.deviceToken == null || !hasSecret)
                _card('Ready?', [
                  _check(loop?.deviceToken != null,
                      loop == null ? 'No Loop profile on this site yet' : (loop.deviceToken == null ? 'Loop profile without a device token' : 'Loop phone found')),
                  _check(hasSecret, hasSecret ? 'API secret available' : 'API secret: asked when you send',
                      fix: hasSecret ? null : () => _secret().then((_) => setState(() {})), fixLabel: 'Enter'),
                ]),
              // The override running now.
              Container(
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: active != null ? _kOn.withValues(alpha: 0.16) : kCard,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: active != null ? _kOn : kBorder),
                ),
                child: active == null
                    ? const Row(children: [
                        Icon(Icons.tune_outlined, color: kMuted),
                        SizedBox(width: 10),
                        Text('No override running', style: TextStyle(fontSize: 16, color: kMuted)),
                      ])
                    : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Row(children: [
                          const Icon(Icons.tune, color: _kOn),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(running?.label ?? (active.name.isEmpty ? 'Override' : active.name),
                                style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: _kOn)),
                          ),
                        ]),
                        const SizedBox(height: 4),
                        Text(
                          active.end == null
                              ? 'Until stopped'
                              : 'Until ${fmtClock(active.end!, t24)} · ${_mins(math.max(0, active.end!.difference(DateTime.now()).inMinutes))} left',
                          style: const TextStyle(fontSize: 15),
                        ),
                        if (running != null) Text(_presetInfo(running), style: const TextStyle(color: kMuted, fontSize: 12)),
                        const SizedBox(height: 12),
                        Row(children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: active.end == null ? null : () => _extend(active, running),
                              icon: const Icon(Icons.more_time),
                              label: const Text('Extend 1 h'),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: FilledButton.icon(
                              style: FilledButton.styleFrom(backgroundColor: kRed, foregroundColor: Colors.white),
                              onPressed: _cancelOverride,
                              icon: const Icon(Icons.stop_circle_outlined),
                              label: const Text('Stop'),
                            ),
                          ),
                        ]),
                      ]),
              ),
              // Pre-meal quick start.
              Section(title: 'Quick start', children: [
                if (premeal != null)
                  presetRow(premeal, last: true)
                else
                  const RowBox(
                    last: true,
                    child: Text(
                      'Pre-meal: Loop does not let its own Pre-meal be started from another phone. '
                      'Add an override preset in Loop named "Pre-meal" (for example target 80–100 mg/dL, 1 hour) '
                      'and it appears here as the quick start.',
                      style: TextStyle(color: kMuted, fontSize: 13),
                    ),
                  ),
              ]),
              Section(title: 'Loop presets', children: [
                if (others.isEmpty)
                  const RowBox(last: true, child: Text('No override presets in Loop\'s profile yet.', style: TextStyle(color: kMuted, fontSize: 13)))
                else
                  for (var i = 0; i < others.length; i++) presetRow(others[i], last: i == others.length - 1),
              ]),
              const Text(
                'Start asks for how long: the preset\'s own time, or another. Every command is confirmed and unlocked '
                'like in Remote control, and Loop shows its own notification on the Loop phone.',
                style: TextStyle(color: kMuted, fontSize: 12, height: 1.4),
              ),
            ]),
          );
        },
      );

  @override
  Widget build(BuildContext context) {
    if (widget.overridesTab) return _overridesTabView();
    return Scaffold(
      appBar: AppBar(title: const Text('Loop remote control'), actions: [
        IconButton(tooltip: 'Settings', icon: const Icon(Icons.tune), onPressed: _settings),
      ]),
      body: ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          final loop = _loop;
          final active = _activeOverride;
          final t = _totp;
          final hasSecret = _otherSite ? (_cmdSecret ?? '').isNotEmpty : (s.flag('apiSecret') || (_savedSecret ?? '').isNotEmpty);
          final loopMax = loop?.maxBolus;
          final bolusLimit = _bolusLimit;
          // Bolus calculator: carbs card (carbs + correction − IOB) and bolus card (correction − IOB).
          final calcCarbs = BolusCalc.now(carbs: _carbs);
          final calcBolus = BolusCalc.now();
          double lim(double u) => u > bolusLimit ? (bolusLimit * 20).floor() / 20 : u;
          final carbInsulin = _carbInsulinEdited ? _carbInsulin : lim(calcCarbs.total);
          final bolus = _bolusEdited ? _bolus : lim(calcBolus.total);
          final allReady = loop?.deviceToken != null && hasSecret && t != null;
          final checks = <Widget>[
            Text('Commands go through $_siteName, which sends them to the Loop phone with Apple\'s push service.',
                style: const TextStyle(color: kMuted, fontSize: 12)),
            const SizedBox(height: 4),
            _check(loop?.deviceToken != null,
                loop == null ? 'No Loop profile on this site yet' : (loop.deviceToken == null ? 'Loop profile without a device token' : 'Loop phone found (${loop.bundleId ?? 'Loop'})')),
            _check(hasSecret, hasSecret ? 'API secret available' : 'API secret: asked when you send', fix: hasSecret ? null : () => _secret().then((_) => setState(() {})), fixLabel: 'Enter'),
            _check(t != null, t != null ? 'One-time password set: ${t.code()} (${t.secondsLeft()} s)' : 'One-time password: needed for carbs and bolus',
                fix: _setupOtp, fixLabel: t != null ? 'Change' : 'Set up'),
          ];
          return AbsorbPointer(
            absorbing: _sending,
            child: ListView(padding: const EdgeInsets.fromLTRB(14, 12, 14, 30), children: [
              if (!allReady) _card('Ready?', checks),
              _wakeButton(),
              const SizedBox(height: 12),
              CardGrid([
                BigCard(
                  icon: Icons.tune_outlined,
                  title: 'Override',
                  sub: active != null ? 'Running: ${active.name.isEmpty ? 'override' : _presetLabel(loop, active.name)}' : 'None running',
                  subColor: active != null ? _kOn : null,
                  selected: _section == 'override',
                  onTap: () => setState(() => _section = _section == 'override' ? null : 'override'),
                ),
                BigCard(
                  icon: Icons.restaurant,
                  title: 'Carbs',
                  sub: '${_carbs.round()} g${carbInsulin > 0 ? ' + ${fmtU(carbInsulin)} U' : ''}',
                  selected: _section == 'carbs',
                  onTap: () => setState(() => _section = _section == 'carbs' ? null : 'carbs'),
                ),
                BigCard(
                  icon: Icons.water_drop_outlined,
                  title: 'Bolus',
                  sub: bolus > 0 ? '${fmtU(bolus)} U${_bolusEdited ? '' : ' suggested'}' : 'No bolus suggested',
                  selected: _section == 'bolus',
                  onTap: () => setState(() => _section = _section == 'bolus' ? null : 'bolus'),
                ),
                BigCard(
                  icon: Icons.settings_outlined,
                  title: 'Settings',
                  sub: allReady ? 'Limits, one-time password, site' : 'Something to set up',
                  subColor: allReady ? null : kAmber,
                  selected: _section == 'settings',
                  onTap: () => setState(() => _section = _section == 'settings' ? null : 'settings'),
                ),
              ]),
              const SizedBox(height: 12),
              if (_section == null)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: Text('Tap a card.', textAlign: TextAlign.center, style: TextStyle(color: kMuted)),
                ),
              if (_section == 'override')
                _card('Override', [
                  if (active != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Text(
                          'Running: ${active.name.isEmpty ? 'override' : _presetLabel(loop, active.name)}'
                          '${active.end == null ? ' (until cancelled)' : ' until ${fmtClock(active.end!, s.flag('time24'))}'}',
                          style: const TextStyle(color: _kOn, fontSize: 16, fontWeight: FontWeight.w700)),
                    ),
                  if (loop == null || loop.presets.isEmpty)
                    const Text('No override presets in Loop\'s profile yet.', style: TextStyle(color: kMuted, fontSize: 13))
                  else
                    Wrap(spacing: 8, runSpacing: 8, children: [
                      for (final p in loop.presets)
                        ActionChip(
                          label: Text(p.label,
                              style: active != null && active.name == p.name
                                  ? const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)
                                  : null),
                          backgroundColor: active != null && active.name == p.name ? _kOn : null,
                          side: active != null && active.name == p.name ? const BorderSide(color: _kOn) : null,
                          onPressed: () => _override(p),
                        ),
                    ]),
                  const SizedBox(height: 8),
                  if (active != null)
                    OutlinedButton.icon(onPressed: _cancelOverride, icon: const Icon(Icons.stop_circle_outlined), label: const Text('Cancel override'))
                  else
                    const Text('No override running', style: TextStyle(color: kMuted, fontSize: 13)),
                ]),
              if (_section == 'carbs')
                _card('Carbs', [
                  StepRow(
                    label: 'Carbs',
                    value: '${_carbs.round()} g',
                    onMinus: () => setState(() => _carbs = (_carbs - 5).clamp(1.0, _maxCarbs)),
                    onPlus: () => setState(() => _carbs = (_carbs + 5).clamp(1.0, _maxCarbs)),
                    onTyped: (v) => setState(() => _carbs = v.roundToDouble().clamp(1.0, _maxCarbs)),
                  ),
                  StepRow(
                    label: 'Absorption time',
                    value: '${fmtU(_absorption)} h',
                    onMinus: () => setState(() => _absorption = (_absorption - 0.5).clamp(0.5, 8.0)),
                    onPlus: () => setState(() => _absorption = (_absorption + 0.5).clamp(0.5, 8.0)),
                    onTyped: (v) => setState(() => _absorption = ((v * 4).round() / 4).clamp(0.5, 8.0)),
                  ),
                  StepRow(
                    label: 'Eaten',
                    value: _carbsAgo == 0 ? 'now' : '$_carbsAgo min ago',
                    onMinus: () => setState(() => _carbsAgo = (_carbsAgo - 15).clamp(0, 120)),
                    onPlus: () => setState(() => _carbsAgo = (_carbsAgo + 15).clamp(0, 120)),
                    onTyped: (v) => setState(() => _carbsAgo = v.round().clamp(0, 120)),
                  ),
                  StepRow(
                    label: 'Insulin with the carbs',
                    hint: _carbInsulinEdited
                        ? 'Changed by you (suggested ${fmtU(lim(calcCarbs.total))} U)'
                        : 'Suggested by the calculator${calcCarbs.total > bolusLimit ? ' (cut to the ${fmtU(bolusLimit)} U limit)' : ''}',
                    value: '${fmtU(carbInsulin)} U',
                    onMinus: () => setState(() {
                      _carbInsulin = ((carbInsulin - 0.05).clamp(0.0, bolusLimit) * 100).round() / 100;
                      _carbInsulinEdited = true;
                    }),
                    onPlus: () => setState(() {
                      _carbInsulin = ((carbInsulin + 0.05).clamp(0.0, bolusLimit) * 100).round() / 100;
                      _carbInsulinEdited = true;
                    }),
                    onTyped: (v) => setState(() {
                      _carbInsulin = ((v.clamp(0.0, bolusLimit)) * 20).round() / 20;
                      _carbInsulinEdited = true;
                    }),
                    last: true,
                  ),
                  if (_carbInsulinEdited)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(onPressed: () => setState(() => _carbInsulinEdited = false), child: Text('Use the suggestion (${fmtU(lim(calcCarbs.total))} U)')),
                    ),
                  _calcTile(calcCarbs),
                  const SizedBox(height: 8),
                  FilledButton(
                    onPressed: () => _sendCarbs(carbInsulin),
                    child: Text(carbInsulin > 0 ? 'Send ${_carbs.round()} g + ${fmtU(carbInsulin)} U to Loop' : 'Send ${_carbs.round()} g to Loop'),
                  ),
                ]),
              if (_section == 'bolus')
                _card('Bolus', [
                  StepRow(
                    label: 'Bolus',
                    hint: '${_bolusEdited ? 'Changed by you' : 'Suggested by the calculator (correction − IOB)'} · limit ${fmtU(bolusLimit)} U'
                        '${loopMax != null ? ' (yours or Loop\'s maximum, the lower)' : ''}',
                    value: '${fmtU(bolus)} U',
                    onMinus: () => setState(() {
                      _bolus = ((bolus - 0.05).clamp(0.0, bolusLimit) * 100).round() / 100;
                      _bolusEdited = true;
                    }),
                    onPlus: () => setState(() {
                      _bolus = ((bolus + 0.05).clamp(0.0, bolusLimit) * 100).round() / 100;
                      _bolusEdited = true;
                    }),
                    onTyped: (v) => setState(() {
                      _bolus = ((v.clamp(0.0, bolusLimit)) * 20).round() / 20;
                      _bolusEdited = true;
                    }),
                    last: true,
                  ),
                  Wrap(spacing: 6, children: [
                    ActionChip(
                        label: const Text('0 U'),
                        onPressed: () => setState(() {
                              _bolus = 0;
                              _bolusEdited = true;
                            })),
                    // Each tap adds (1 + 0.5 = 1.5 U), up to the limit.
                    for (final v in [0.25, 0.5, 1.0, 2.0])
                      if (v <= bolusLimit)
                        ActionChip(
                            label: Text('+${fmtU(v)} U'),
                            onPressed: () => setState(() {
                                  _bolus = ((bolus + v).clamp(0.0, bolusLimit) * 20).round() / 20;
                                  _bolusEdited = true;
                                })),
                    if (_bolusEdited) ActionChip(label: Text('Suggested ${fmtU(lim(calcBolus.total))} U'), onPressed: () => setState(() => _bolusEdited = false)),
                  ]),
                  _calcTile(calcBolus),
                  const SizedBox(height: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(backgroundColor: const Color(0xFF3D7BF7)),
                    onPressed: bolus > 0 ? () => _sendBolus(bolus) : null,
                    child: Text(bolus > 0 ? 'Send ${fmtU(bolus)} U bolus to Loop' : 'No bolus suggested'),
                  ),
                ]),
              if (_sending) const Center(child: Padding(padding: EdgeInsets.all(8), child: CircularProgressIndicator())),
              const SizedBox(height: 12),
              if (_section == 'settings')
                _card('Settings', [
                  if (allReady) ...checks,
                  if (allReady) const SizedBox(height: 6),
                  OutlinedButton.icon(onPressed: _settings, icon: const Icon(Icons.tune), label: const Text('Limits, name and command site')),
                  const SizedBox(height: 6),
                  OutlinedButton.icon(
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BolusCalcScreen())),
                    icon: const Icon(Icons.calculate_outlined),
                    label: const Text('Bolus calculator'),
                  ),
                ]),
              const Text(
                'Remote commands must be turned on in Loop (Settings › Services › Nightscout › Remote Commands). '
                'Loop checks every command against its own limits and shows a notification on the Loop phone.',
                style: TextStyle(color: kMuted, fontSize: 12),
              ),
            ]),
          );
        },
      ),
    );
  }
}


enum _LoopAnswer { received, refused, unknown, anyway }

/// Waits (up to 4 minutes) for Loop to answer a command: its carb entry or
/// bolus showing on the site, or the error Loop writes there (for example
/// "Password is incorrect": the one-time code did not match).
class _LoopWatchDialog extends StatefulWidget {
  final DateTime sentAt;
  final Set<String> before;
  final double? carbs;
  final DateTime? carbsTime;
  final double? bolus;
  final String? extra;
  const _LoopWatchDialog({required this.sentAt, required this.before, this.carbs, this.carbsTime, this.bolus, this.extra});
  @override
  State<_LoopWatchDialog> createState() => _LoopWatchDialogState();
}

class _LoopWatchDialogState extends State<_LoopWatchDialog> {
  Timer? _timer;
  bool? _carbsOk; // null waiting, true received, false refused
  bool? _bolusOk;
  String? _why;
  bool _timedOut = false;

  @override
  void initState() {
    super.initState();
    if (widget.carbs == null) _carbsOk = true;
    if (widget.bolus == null) _bolusOk = true;
    _timer = Timer.periodic(const Duration(seconds: 10), (_) => _check());
    Future.delayed(const Duration(seconds: 4), _check);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _check() async {
    if (!mounted) return;
    try {
      await app.refresh(full: true);
    } catch (_) {}
    if (!mounted) return;
    String key(Treatment t) => '${t.t.millisecondsSinceEpoch}|${t.type}|${t.carbs}|${t.insulin}|${t.notes.hashCode}';
    final fresh = app.treatments.where((t) => !widget.before.contains(key(t))).toList();
    final from = widget.sentAt.subtract(const Duration(minutes: 1));
    setState(() {
      if (_carbsOk == null) {
        final ct = widget.carbsTime ?? widget.sentAt;
        if (fresh.any((t) => (t.carbs ?? 0) > 0 && ((t.carbs ?? 0) - widget.carbs!).abs() < 0.6 && t.t.difference(ct).inMinutes.abs() <= 10)) _carbsOk = true;
      }
      if (_bolusOk == null) {
        if (fresh.any((t) => (t.insulin ?? 0) > 0 && ((t.insulin ?? 0) - widget.bolus!).abs() < 0.051 && !t.t.isBefore(from))) _bolusOk = true;
      }
      for (final t in fresh) {
        final n = t.notes;
        if (t.t.isBefore(from) || !(n.contains('Password is incorrect') || n.startsWith('Error'))) continue;
        _why = n.contains('Password is incorrect')
            ? 'Loop refused it: the one-time code did not match. Check that the QR code in Remote control › Settings is the one of the Loop phone, and that the phone clocks are set automatically.'
            : n.split('\n').first;
        if (n.contains('Bolus')) {
          _bolusOk ??= false;
        } else {
          _carbsOk ??= false;
        }
      }
      if (DateTime.now().difference(widget.sentAt).inMinutes >= 4) _timedOut = true;
    });
    if ((_carbsOk != null && _bolusOk != null) || _timedOut) _timer?.cancel();
  }

  Widget _line(String text, bool? ok) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(children: [
          ok == null
              ? (_timedOut ? const Icon(Icons.help_outline, color: kAmber) : const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)))
              : Icon(ok ? Icons.check_circle : Icons.cancel, color: ok ? kGreen : kRed),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 15))),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    final done = _carbsOk != null && _bolusOk != null;
    final allOk = _carbsOk == true && _bolusOk == true;
    final refused = _carbsOk == false || _bolusOk == false;
    return AlertDialog(
      title: Text(done ? (allOk ? 'Received by Loop' : 'Refused by Loop') : (_timedOut ? 'No answer from Loop yet' : 'Sent: waiting for Loop…')),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (widget.carbs != null) _line('${widget.carbs!.round()} g carbs', _carbsOk),
        if (widget.bolus != null) _line('${fmtU(widget.bolus!)} U bolus', _bolusOk),
        if (widget.extra != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text(widget.extra!, style: const TextStyle(color: kAmber))),
        if (_why != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_why!, style: const TextStyle(color: kRed, fontSize: 13))),
        if (_timedOut && !done)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('Loop has not shown it on the site yet (its phone may have no internet). Look at the Loop phone before sending again.',
                style: TextStyle(color: kMuted, fontSize: 13)),
          ),
        if (!done && !_timedOut)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('Usually within a minute. You can close this: nothing is sent again.', style: TextStyle(color: kMuted, fontSize: 12)),
          ),
      ]),
      actions: [
        if (!done && _timedOut && widget.carbs != null)
          TextButton(onPressed: () => Navigator.pop(context, _LoopAnswer.anyway), child: const Text('Count it as received')),
        FilledButton(
          onPressed: () => Navigator.pop(context, done ? (refused ? _LoopAnswer.refused : _LoopAnswer.received) : _LoopAnswer.unknown),
          child: Text(done ? 'OK' : 'Close'),
        ),
      ],
    );
  }
}
