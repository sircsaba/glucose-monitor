import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../data/nightscout.dart';
import '../logic/glucose.dart';
import '../state/app_state.dart';
import 'common.dart';

/// One sensor, put together from its Sensor Start / Change and Sensor Stop on the site.
class SensorLife {
  DateTime? start;
  DateTime? end;
  String serial;
  String product;
  String endedHow; // from the Sensor Stop, or "Next sensor started"
  String startedBy;
  SensorLife({this.start, this.end, this.serial = '', this.product = '', this.endedHow = '', this.startedBy = ''});

  Duration? get worn => start == null ? null : (end ?? DateTime.now()).difference(start!);
  bool get running => end == null;
}

/// Sensors from the site's Sensor Start / Change / Stop treatments, oldest first.
List<SensorLife> buildSensorLives(List<SensorEvent> events) {
  final out = <SensorLife>[];
  SensorLife? open;
  for (final e in events) {
    if (e.type == 'Sensor Stop') {
      // The open sensor (same serial, or no serial known), or one known only from its stop.
      SensorLife? s = open;
      if (s != null && e.serial.isNotEmpty && s.serial.isNotEmpty && s.serial != e.serial) {
        s = out.lastWhere((x) => x.serial == e.serial && x.end == null, orElse: () => SensorLife());
        if (s.start == null && s.serial.isEmpty) s = null;
      }
      if (s == null) {
        // Already closed (a stop sent twice) or a sensor whose start is not on the site.
        if (out.any((x) => x.serial.isNotEmpty && x.serial == e.serial && x.end != null)) continue;
        s = SensorLife(start: e.startedAt, serial: e.serial, product: e.product);
        out.add(s);
      }
      s.end = e.t;
      s.endedHow = e.reason.isNotEmpty ? e.reason : 'Stopped';
      if (s.serial.isEmpty) s.serial = e.serial;
      if (s.product.isEmpty) s.product = e.product;
      if (identical(s, open)) open = null;
      continue;
    }
    // Sensor Start / Change: the same sensor again (two apps or scripts recorded it)?
    if (open != null && open.start != null && e.t.difference(open.start!).inMinutes.abs() <= 15 &&
        (e.serial.isEmpty || open.serial.isEmpty || e.serial == open.serial)) {
      if (open.serial.isEmpty) open.serial = e.serial;
      if (open.product.isEmpty) open.product = e.product;
      continue;
    }
    if (open != null && open.end == null) {
      open.end = e.t;
      open.endedHow = 'Next sensor started';
    }
    open = SensorLife(start: e.t, serial: e.serial, product: e.product, startedBy: e.enteredBy);
    out.add(open);
  }
  // A Libre sensor stops by itself after its life plus the grace period.
  for (final s in out) {
    if (s.end == null && s.start != null) {
      final p = s.product.toLowerCase();
      final life = p.contains('libre') ? const Duration(days: 15, hours: 12) : (p.contains('g7') ? const Duration(days: 10, hours: 12) : null);
      if (life != null && DateTime.now().isAfter(s.start!.add(life))) {
        s.end = s.start!.add(life);
        s.endedHow = 'End of sensor life';
      }
    }
  }
  return out;
}

class SensorHistoryScreen extends StatefulWidget {
  const SensorHistoryScreen({super.key});

  @override
  State<SensorHistoryScreen> createState() => _SensorHistoryScreenState();
}

class _SensorHistoryScreenState extends State<SensorHistoryScreen> {
  List<SensorLife>? _list; // newest first
  String? _error;
  bool _busy = false;

  bool get _h24 => app.settings.flag('time24');
  String _date(DateTime d) => '${d.year}-${two(d.month)}-${two(d.day)} ${fmtClock(d, _h24)}';

  static String dur(Duration d) {
    final m = d.inMinutes;
    final days = m ~/ 1440, h = (m % 1440) ~/ 60, min = m % 60;
    if (days > 0) return '$days d $h h';
    if (h > 0) return '$h h $min min';
    return '$min min';
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _error = null;
      _list = null;
    });
    try {
      final ev = await app.client.sensorEvents(days: 365);
      if (!mounted) return;
      setState(() => _list = buildSensorLives(ev).reversed.toList());
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not read the sensors from the site: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final list = _list;
    return Scaffold(
      appBar: AppBar(title: const Text('Sensor history'), actions: [
        IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: _load),
        IconButton(
          tooltip: 'Print',
          icon: const Icon(Icons.print_outlined),
          onPressed: _busy || list == null || list.isEmpty ? null : () => _run(() async => Printing.layoutPdf(onLayout: (_) => _pdf(), name: _fileName())),
        ),
        IconButton(
          tooltip: 'Save or share as PDF',
          icon: const Icon(Icons.ios_share),
          onPressed: _busy || list == null || list.isEmpty ? null : () => _run(() async => Printing.sharePdf(bytes: await _pdf(), filename: '${_fileName()}.pdf')),
        ),
      ]),
      body: _error != null
          ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!, style: const TextStyle(color: kAmber))))
          : list == null
              ? const Center(child: CircularProgressIndicator())
              : list.isEmpty
                  ? const Center(
                      child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Text('No Sensor Start on the site in the last 12 months.', style: TextStyle(color: kMuted))))
                  : ListView(padding: const EdgeInsets.fromLTRB(14, 10, 14, 30), children: [
                      _summary(list),
                      const SizedBox(height: 10),
                      for (final s in list) _card(s),
                      const Padding(
                        padding: EdgeInsets.only(top: 8),
                        child: Text(
                            'From the Sensor Start and Sensor Stop entries on the site (last 12 months). MG Libre Reader records both, '
                            'with the serial and how the sensor ended. A sensor with no Sensor Stop ends when the next one starts.',
                            style: TextStyle(color: kMuted, fontSize: 12)),
                      ),
                    ]),
    );
  }

  Widget _summary(List<SensorLife> list) {
    final done = list.where((s) => !s.running && s.worn != null).toList();
    if (done.isEmpty) return const SizedBox.shrink();
    final avg = Duration(minutes: done.map((s) => s.worn!.inMinutes).reduce((a, b) => a + b) ~/ done.length);
    return Text('${list.length} sensors · average worn ${dur(avg)}', style: const TextStyle(color: kMuted, fontSize: 13));
  }

  Widget _card(SensorLife s) {
    final title = [if (s.product.isNotEmpty) s.product, if (s.serial.isNotEmpty) s.serial].join(' · ');
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
          color: kCard, borderRadius: BorderRadius.circular(12), border: s.running ? Border.all(color: kAccent) : null),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(title.isEmpty ? 'Sensor' : title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600))),
          if (s.running)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(color: kAccent.withValues(alpha: 0.2), borderRadius: BorderRadius.circular(8)),
              child: const Text('In use', style: TextStyle(color: kAccent, fontSize: 12, fontWeight: FontWeight.w600)),
            ),
        ]),
        const SizedBox(height: 6),
        _row('Started', s.start == null ? '–' : _date(s.start!)),
        _row('Ended', s.end == null ? '–' : _date(s.end!)),
        _row(s.running ? 'Worn so far' : 'Worn', s.worn == null ? '–' : dur(s.worn!)),
        if (s.endedHow.isNotEmpty) _row('How it ended', s.endedHow),
        if (s.startedBy.isNotEmpty) _row('Recorded by', s.startedBy),
      ]),
    );
  }

  Widget _row(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 110, child: Text(k, style: const TextStyle(color: kMuted, fontSize: 13))),
          Expanded(child: Text(v, style: kMono.copyWith(fontSize: 14))),
        ]),
      );

  Future<void> _run(Future<void> Function() f) async {
    setState(() => _busy = true);
    try {
      await f();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not make the PDF: $e')));
    }
    if (mounted) setState(() => _busy = false);
  }

  String _fileName() {
    final d = DateTime.now();
    return 'sensor_history_${d.year}-${two(d.month)}-${two(d.day)}';
  }

  Future<Uint8List> _pdf() async {
    final list = _list ?? const <SensorLife>[];
    final now = DateTime.now();
    final doc = pw.Document(title: 'Sensor history');
    doc.addPage(pw.MultiPage(
      pageTheme: const pw.PageTheme(pageFormat: PdfPageFormat.letter, margin: pw.EdgeInsets.all(32)),
      footer: (c) => pw.Row(children: [
        pw.Expanded(child: pw.Text('Monitor Glucose - sensor history - printed ${_date(now)}', style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey700))),
        pw.Text('Page ${c.pageNumber} of ${c.pagesCount}', style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey700)),
      ]),
      build: (_) => [
        pw.Text('Sensor history', style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold)),
        pw.SizedBox(height: 8),
        pw.TableHelper.fromTextArray(
          headers: ['Sensor', 'Serial', 'Started', 'Ended', 'Worn', 'How it ended'],
          data: [
            for (final s in list)
              [
                s.product,
                s.serial,
                s.start == null ? '-' : _date(s.start!),
                s.end == null ? 'in use' : _date(s.end!),
                s.worn == null ? '-' : dur(s.worn!),
                s.endedHow,
              ]
          ],
          headerStyle: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold),
          cellStyle: const pw.TextStyle(fontSize: 8.5),
          cellAlignment: pw.Alignment.centerLeft,
          cellPadding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 3),
          border: const pw.TableBorder(horizontalInside: pw.BorderSide(color: PdfColors.grey300, width: 0.5)),
        ),
      ],
    ));
    return doc.save();
  }
}
