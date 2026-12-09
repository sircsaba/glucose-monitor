import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../logic/glucose.dart';
import '../logic/insulin.dart';
import '../logic/profile.dart';
import '../state/app_state.dart';
import 'common.dart';

/// Therapy profiles from the site (as Loop, Trio or AAPS upload them): basal rates, carb ratios,
/// insulin sensitivity and targets by time of day. Read-only; can be printed or saved as a PDF.
class ProfilesScreen extends StatefulWidget {
  const ProfilesScreen({super.key});

  @override
  State<ProfilesScreen> createState() => _ProfilesScreenState();
}

class _ProfilesScreenState extends State<ProfilesScreen> {
  bool _busy = false;

  bool get _mmol => app.mmol;
  bool get _h24 => app.settings.flag('time24');

  String _time(int sec) => fmtMinutesOfDay(sec ~/ 60, _h24);
  String _date(DateTime d) => '${d.year}-${two(d.month)}-${two(d.day)} ${fmtClock(d, _h24)}';
  String _isf(double mgPerU) => '${fmtBg(mgPerU, _mmol)} ${unitLabel(_mmol)}/U';

  /// Target ranges by time: the low and high schedules merged.
  List<(int, String)> _targets(ProfileDoc p) {
    final times = <int>{...p.targetLow.map((e) => e.sec), ...p.targetHigh.map((e) => e.sec)}.toList()..sort();
    double? at(List<TimedValue> l, int s) {
      if (l.isEmpty) return null;
      var v = l.first.v;
      for (final x in l) {
        if (x.sec <= s) v = x.v;
      }
      return v;
    }

    return [
      for (final s in times)
        (s, () {
          final lo = at(p.targetLow, s), hi = at(p.targetHigh, s);
          if (lo == null && hi == null) return '–';
          if (lo == null || hi == null || (lo - hi).abs() < 0.5) return '${fmtBg((lo ?? hi)!, _mmol)} ${unitLabel(_mmol)}';
          return '${fmtBg(lo, _mmol)}–${fmtBg(hi, _mmol)} ${unitLabel(_mmol)}';
        }()),
    ];
  }

  String _preset(OverridePreset o) {
    final parts = <String>[
      if (o.scale != null) 'insulin ${(o.scale! * 100).round()} %',
      if (o.targetLo != null && o.targetHi != null)
        (o.targetLo! - o.targetHi!).abs() < 0.5
            ? 'target ${fmtBg(o.targetLo!, _mmol)}'
            : 'target ${fmtBg(o.targetLo!, _mmol)}–${fmtBg(o.targetHi!, _mmol)}',
      o.durationMin == null ? 'until cancelled' : _dur(o.durationMin!),
    ];
    return parts.join(' · ');
  }

  String _dur(int m) => m < 60 ? '$m min' : (m % 60 == 0 ? '${m ~/ 60} h' : '${m ~/ 60} h ${m % 60} min');

  /// The profiles to show: the one in use first, then the older ones (newest first).
  (ProfileDoc?, List<ProfileDoc>) _lists() {
    final all = app.profiles;
    final now = DateTime.now();
    final current = profileAt(all, now);
    // The last 20 earlier ones (the app sends a new profile at each settings change).
    return (current, [for (final p in all) if (!identical(p, current)) p].take(20).toList());
  }

  // ---------------------------------------------------------------- screen

  @override
  Widget build(BuildContext context) {
    final (current, others) = _lists();
    final inUse = profileNameAt(app.treatments, app.profiles, DateTime.now());
    return Scaffold(
      appBar: AppBar(title: const Text('Profiles'), actions: [
        IconButton(
          tooltip: 'Print',
          icon: const Icon(Icons.print_outlined),
          onPressed: _busy || current == null ? null : () => _run(() async => Printing.layoutPdf(onLayout: (_) => _pdf(), name: _fileName())),
        ),
        IconButton(
          tooltip: 'Save or share as PDF',
          icon: const Icon(Icons.ios_share),
          onPressed: _busy || current == null ? null : () => _run(() async => Printing.sharePdf(bytes: await _pdf(), filename: '${_fileName()}.pdf')),
        ),
      ]),
      body: current == null
          ? const Center(child: Padding(padding: EdgeInsets.all(24), child: Text('No profile on the site yet.', style: TextStyle(color: kMuted))))
          : ListView(padding: const EdgeInsets.fromLTRB(14, 10, 14, 30), children: [
              if (inUse.isNotEmpty && inUse != current.name)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('Profile switched to "$inUse" (see Treatment log). Shown below: the latest profile sent by the app.',
                      style: const TextStyle(color: kAmber, fontSize: 13)),
                ),
              _profileCard(current, inUseNow: true),
              if (others.isNotEmpty) ...[
                const SizedBox(height: 18),
                const Text('Earlier profiles', style: TextStyle(color: kMuted, fontSize: 13, fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                for (final p in others)
                  Card(
                    color: kCard,
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ExpansionTile(
                      title: Text(p.name),
                      subtitle: Text('From ${_date(p.start)}', style: const TextStyle(color: kMuted, fontSize: 12)),
                      childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                      children: [_profileBody(p)],
                    ),
                  ),
              ],
            ]),
    );
  }

  Widget _profileCard(ProfileDoc p, {required bool inUseNow}) => Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(14), border: Border.all(color: kAccent)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text(p.name, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600))),
            if (inUseNow)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(color: kAccent.withValues(alpha: 0.2), borderRadius: BorderRadius.circular(8)),
                child: const Text('In use', style: TextStyle(color: kAccent, fontSize: 12, fontWeight: FontWeight.w600)),
              ),
          ]),
          Text('Since ${_date(p.start)}', style: const TextStyle(color: kMuted, fontSize: 12)),
          const SizedBox(height: 10),
          _profileBody(p),
        ]),
      );

  Widget _profileBody(ProfileDoc p) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 16, runSpacing: 4, children: [
          _fact('Basal per day', '${fmtU(double.parse(p.dailyBasal.toStringAsFixed(2)))} U'),
          if (p.maxBolus != null) _fact('Maximum bolus', '${fmtU(p.maxBolus!)} U'),
        ]),
        _table('Basal rates', [for (final b in p.basal) (_time(b.sec), '${fmtU(b.v)} U/h')]),
        _table('Carb ratios', [for (final c in p.carbRatio) (_time(c.sec), '1 U : ${fmtU(c.v)} g')]),
        _table('Insulin sensitivity (ISF)', [for (final s in p.sens) (_time(s.sec), _isf(s.v))]),
        _table('Target range', [for (final t in _targets(p)) (_time(t.$1), t.$2)]),
        if (p.presets.isNotEmpty) _table('Override presets', [for (final o in p.presets) (o.label, _preset(o))], firstWide: true),
      ]);

  Widget _fact(String label, String value) => Text.rich(TextSpan(children: [
        TextSpan(text: '$label  ', style: const TextStyle(color: kMuted, fontSize: 13)),
        TextSpan(text: value, style: kMono.copyWith(fontSize: 14, fontWeight: FontWeight.w600)),
      ]));

  Widget _table(String title, List<(String, String)> rows, {bool firstWide = false}) {
    if (rows.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: const TextStyle(color: kMuted, fontSize: 13, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        for (final r in rows)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 5),
            decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: kLine))),
            child: Row(children: [
              SizedBox(width: firstWide ? 150 : 90, child: Text(r.$1, style: kMono.copyWith(fontSize: 14))),
              Expanded(child: Text(r.$2, style: kMono.copyWith(fontSize: 14, fontWeight: FontWeight.w600))),
            ]),
          ),
      ]),
    );
  }

  Future<void> _run(Future<void> Function() f) async {
    setState(() => _busy = true);
    try {
      await f();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not make the PDF: $e')));
    }
    if (mounted) setState(() => _busy = false);
  }

  // ---------------------------------------------------------------- PDF

  String _fileName() {
    final d = DateTime.now();
    return 'profiles_${d.year}-${two(d.month)}-${two(d.day)}';
  }

  Future<Uint8List> _pdf() async {
    final (current, others) = _lists();
    final now = DateTime.now();
    String clean(String s) => s.replaceAll('–', '-').replaceAll('·', '-');
    final doc = pw.Document(title: 'Profiles');

    pw.Widget table(String title, List<(String, String)> rows) => rows.isEmpty
        ? pw.SizedBox()
        : pw.Padding(
            padding: const pw.EdgeInsets.only(top: 8),
            child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
              pw.Text(title, style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold)),
              pw.SizedBox(height: 2),
              pw.TableHelper.fromTextArray(
                data: [for (final r in rows) [clean(r.$1), clean(r.$2)]],
                cellStyle: const pw.TextStyle(fontSize: 9),
                cellAlignments: {0: pw.Alignment.centerLeft, 1: pw.Alignment.centerLeft},
                columnWidths: {0: const pw.FixedColumnWidth(110), 1: const pw.FlexColumnWidth()},
                cellPadding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                border: const pw.TableBorder(horizontalInside: pw.BorderSide(color: PdfColors.grey300, width: 0.5)),
              ),
            ]),
          );

    List<pw.Widget> profile(ProfileDoc p, String heading) => [
          pw.SizedBox(height: 10),
          pw.Text(heading, style: pw.TextStyle(fontSize: 13, fontWeight: pw.FontWeight.bold)),
          pw.Text('Since ${_date(p.start)}   -   basal per day ${fmtU(double.parse(p.dailyBasal.toStringAsFixed(2)))} U'
              '${p.maxBolus != null ? '   -   maximum bolus ${fmtU(p.maxBolus!)} U' : ''}', style: const pw.TextStyle(fontSize: 9)),
          table('Basal rates', [for (final b in p.basal) (_time(b.sec), '${fmtU(b.v)} U/h')]),
          table('Carb ratios', [for (final c in p.carbRatio) (_time(c.sec), '1 U : ${fmtU(c.v)} g')]),
          table('Insulin sensitivity (ISF)', [for (final s in p.sens) (_time(s.sec), _isf(s.v))]),
          table('Target range', [for (final t in _targets(p)) (_time(t.$1), t.$2)]),
          if (p.presets.isNotEmpty) table('Override presets', [for (final o in p.presets) (o.label, _preset(o))]),
        ];

    doc.addPage(pw.MultiPage(
      pageTheme: const pw.PageTheme(pageFormat: PdfPageFormat.letter, margin: pw.EdgeInsets.all(32)),
      footer: (c) => pw.Row(children: [
        pw.Expanded(child: pw.Text('Monitor Glucose - profiles - printed ${_date(now)}', style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey700))),
        pw.Text('Page ${c.pageNumber} of ${c.pagesCount}', style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey700)),
      ]),
      build: (_) => [
        pw.Text('Profiles', style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold)),
        pw.Text('Units: ${unitLabel(_mmol)}', style: const pw.TextStyle(fontSize: 9)),
        if (current != null) ...profile(current, '${current.name} (in use)'),
        if (others.isNotEmpty) ...[
          pw.SizedBox(height: 14),
          pw.Text('Earlier profiles', style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold, color: PdfColors.grey800)),
          for (final p in others) ...profile(p, p.name),
        ],
      ],
    ));
    return doc.save();
  }
}
