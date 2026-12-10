import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';

import '../logic/faults.dart';
import '../logic/glucose.dart';
import '../logic/insulin.dart';
import '../logic/profile.dart';
import '../state/app_state.dart';
import '../state/settings.dart';
import 'bg_chart.dart';
import 'common.dart';
import '../plus.dart';
import 'quick_alarms_screen.dart';
import 'remote_screen.dart';
import 'reports_screen.dart';
import 'settings/menu_screen.dart';
import 'target_screen.dart';
import 'treat_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _tab = 0;

  // Monitor Glucose Plus and web: Overrides in place of Target (the Target
  // alert moves to the Alarms tab). The store version keeps Target.
  static const _tabs = [
    (Icons.show_chart, 'Live'),
    (Icons.add_circle_outline, 'Treat'),
    kRemote ? (Icons.tune, 'Overrides') : (Icons.flag_outlined, 'Target'),
    (Icons.bar_chart, 'Reports'),
    (Icons.notifications_none, 'Alarms'),
  ];
  static const _middleTab = 2;
  static const _alarmsTab = 4;

  /// Light background on a tab button: Target (or, in Plus, Alarms) while a
  /// target alert is active; Overrides in green while an override runs.
  Color? _tabTint(int i) {
    if (kRemote && i == _middleTab) return activeOverride() != null ? kOverrideOn.withValues(alpha: 0.45) : null;
    final w = app.target;
    if (w == null || i != (kRemote ? _alarmsTab : _middleTab)) return null;
    return Color(w.color).withValues(alpha: 0.35);
  }

  /// Thin bottom bar: on a computer by default, or as set.
  bool _compactNav(BuildContext context) {
    final mode = app.settings.integer('navCompact');
    return mode == 1 || (mode == 0 && (DayView.isWide(context) || DayView.phoneSideways(context)));
  }

  /// About 40 px high instead of 80: icon and name side by side.
  Widget _thinBar() {
    return Material(
      color: const Color(0xFF11161D),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 40,
          child: Row(children: [
            for (var i = 0; i < _tabs.length; i++)
              Expanded(
                child: InkWell(
                  onTap: () => setState(() => _tab = i),
                  child: Container(
                    margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                    decoration: BoxDecoration(
                      color: _tabTint(i) ?? (_tab == i ? const Color(0xFF12303D) : Colors.transparent),
                      borderRadius: BorderRadius.circular(15),
                      border: _tabTint(i) != null && _tab == i ? Border.all(color: kText.withValues(alpha: 0.5)) : null,
                    ),
                    child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Icon(_tabs[i].$1, size: 18, color: _tab == i ? kText : kMuted),
                      const SizedBox(width: 6),
                      Text(_tabs[i].$2, style: TextStyle(fontSize: 13, color: _tab == i ? kText : kMuted)),
                    ]),
                  ),
                ),
              ),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: app, builder: (c, _) => _scaffold(c));

  Widget _scaffold(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: IndexedStack(
          index: _tab,
          children: const [LiveScreen(), TreatScreen(), kRemote ? RemoteScreen(overridesTab: true) : TargetScreen(), ReportsScreen(), QuickAlarmsScreen()],
        ),
      ),
      bottomNavigationBar: _compactNav(context) ? _thinBar() : NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: [
          for (var i = 0; i < _tabs.length; i++)
            NavigationDestination(
              icon: _tabTint(i) == null
                  ? Icon(_tabs[i].$1)
                  : Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                      decoration: BoxDecoration(color: _tabTint(i), borderRadius: BorderRadius.circular(14)),
                      child: Icon(_tabs[i].$1, color: kText),
                    ),
              label: _tabs[i].$2,
            ),
        ],
      ),
    );
  }
}

class LiveScreen extends StatelessWidget {
  const LiveScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        const pad = EdgeInsets.fromLTRB(12, 2, 12, 12);
        if (DayView.splitNow(context)) {
          // Phone on its side: everything but the graph on the left (scrolls if
          // needed), the graph filling the right side.
          final leftPct = app.settings.integer('splitLeft').clamp(25, 70);
          return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(
              flex: leftPct,
              child: RefreshIndicator(
                onRefresh: () => app.refresh(),
                child: ListView(padding: const EdgeInsets.fromLTRB(10, 2, 6, 8), children: const [DayView(part: 1)]),
              ),
            ),
            Expanded(
              flex: 100 - leftPct,
              child: const Padding(
                padding: EdgeInsets.fromLTRB(4, 4, 8, 6),
                child: DayView(part: 2, fill: true),
              ),
            ),
          ]);
        }
        if (!DayView.fitsGraph(context)) {
          return RefreshIndicator(
            onRefresh: () => app.refresh(),
            child: ListView(padding: pad, children: const [DayView()]),
          );
        }
        // The graph takes the room that is left, so everything fits the screen.
        // On a screen too small for that, the page scrolls instead.
        return RefreshIndicator(
          onRefresh: () => app.refresh(),
          child: const CustomScrollView(slivers: [
            SliverPadding(
              padding: pad,
              sliver: SliverFillRemaining(hasScrollBody: false, child: DayView(fill: true)),
            ),
          ]),
        );
      },
    );
  }
}

/// The main screen, laid out from Settings › Day view layout: each element has
/// its own size, colour, alignment, width share and line. Used by the Live tab
/// and by the layout editor preview ([preview], [highlight], [onSelect]).
class DayView extends StatefulWidget {
  final bool preview;
  final String? highlight;
  final ValueChanged<String>? onSelect;
  final bool? wide; // preview: which default to show
  final bool fill; // the graph takes the height that is left
  final int part; // 0 everything, 1 everything but the graph, 2 the graph only
  const DayView({super.key, this.preview = false, this.highlight, this.onSelect, this.wide, this.fill = false, this.part = 0});

  /// A computer (Windows, Mac, Linux), also in a browser.
  static bool get onComputer =>
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.linux;

  /// A phone turned on its side (short screen, wider than tall). Never on a
  /// computer, even a small laptop screen, unless the phone layout is chosen.
  static bool phoneSideways(BuildContext context) {
    final mode = app.settings.integer('screenMode');
    if (mode == 1 || (mode == 0 && onComputer)) return false;
    final size = MediaQuery.of(context).size;
    return size.width > size.height && size.shortestSide < 600;
  }

  /// Phone on its side with the split setting on: values left, graph right.
  static bool splitNow(BuildContext context) => app.settings.flag('landSplit') && phoneSideways(context);

  /// Graph height: fit the screen (on a computer by default), or the fixed size.
  static bool fitsGraph(BuildContext context) {
    final mode = app.settings.integer('graphFit');
    return mode == 1 || (mode == 0 && isWide(context));
  }

  /// A computer screen or a wide window: picks the compact, larger default.
  static bool isWide(BuildContext context) {
    final mode = app.settings.integer('screenMode');
    if (mode == 1) return true;
    if (mode == 2) return false;
    final size = MediaQuery.of(context).size;
    // A computer in landscape is a computer, even with a small window.
    if (onComputer && size.width > size.height && size.width >= 600) return true;
    return size.width >= 900 && size.width > size.height;
  }

  @override
  State<DayView> createState() => _DayViewState();
}

class _DayViewState extends State<DayView> {
  int? _hours;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    // Keeps the clock and "min ago" current between data refreshes.
    _tick = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  static Alignment _align(String a) => a == 'left' ? Alignment.centerLeft : (a == 'right' ? Alignment.centerRight : Alignment.center);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: app,
        builder: (c, _) => _content(c, widget.wide ?? DayView.isWide(c)),
      );

  Widget _content(BuildContext context, bool wide) {
    final s = app.settings;
    final mmol = s.mmol;
    final l = app.latest;
    final age = app.age;
    final stale = app.isStale;
    final zc = l == null || stale ? kMuted : app.colorFor(l.mg);
    final d = app.device;
    final now = DateTime.now();
    final buttons = app.graphButtons;
    final hours = _hours != null && buttons.contains(_hours) ? _hours! : s.integer('graphHours');
    final loopAge = d?.loopTime == null ? null : now.difference(d!.loopTime!);
    final bolus = app.lastBolus;
    final carbs = app.lastCarbs;
    final delta = app.delta5;

    String reservoir() {
      if (d?.reservoirText != null) return d!.reservoirText!;
      if (d?.reservoir != null) return '${d!.reservoir!.round()}U';
      return '–';
    }

    String battery() {
      if (d?.pumpBattery != null) return '${d!.pumpBattery}%';
      if (d?.pumpVolts != null) return '${d!.pumpVolts!.toStringAsFixed(2)}V';
      return '–';
    }

    String ageOf(DateTime? t) => t == null ? '–' : fmtAge(now.difference(t));

    Widget content(LineCfg c) {
      final col = c.zoneColor ? zc : Color(c.color);
      final size = c.size;
      final weight = c.bold ? FontWeight.w600 : FontWeight.w400;
      final align = _align(c.align);

      // "Label value" on one line, or the label above the value (stack).
      Widget pair(String label, String value, {Color? labelColor, String? sub, IconData? icon, Color? valueColor, bool strong = false}) {
        final valueStyle = kMono.copyWith(color: valueColor ?? col, fontSize: size, fontWeight: strong ? FontWeight.w800 : weight);
        if (c.stack) {
          final cross = c.align == 'left'
              ? CrossAxisAlignment.start
              : (c.align == 'right' ? CrossAxisAlignment.end : CrossAxisAlignment.center);
          return Column(crossAxisAlignment: cross, mainAxisSize: MainAxisSize.min, children: [
            Text(label, maxLines: 1, style: TextStyle(color: labelColor ?? kMuted, fontSize: size < 18 ? 12 : size * 0.66)),
            const SizedBox(height: 2),
            FittedBox(
                fit: BoxFit.scaleDown,
                alignment: align,
                child: icon == null
                    ? Text(value, maxLines: 1, style: valueStyle)
                    : Row(mainAxisSize: MainAxisSize.min, children: [
                        Text(value, maxLines: 1, style: valueStyle),
                        const SizedBox(width: 4),
                        Icon(icon, size: size * 0.9, color: col),
                      ])),
            if (sub != null)
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: align,
                child: Text(sub, maxLines: 1, style: TextStyle(color: kAmber, fontSize: size < 18 ? 11 : size * 0.6)),
              ),
          ]);
        }
        return FittedBox(
          fit: BoxFit.scaleDown,
          alignment: align,
          child: Text.rich(
            TextSpan(children: [
              TextSpan(text: '$label ', style: TextStyle(color: labelColor ?? kMuted, fontSize: size * 0.85)),
              TextSpan(text: value, style: valueStyle),
              if (icon != null) ...[
                const TextSpan(text: ' '),
                WidgetSpan(alignment: PlaceholderAlignment.middle, child: Icon(icon, size: size * 0.9, color: col)),
              ],
            ]),
            maxLines: 1,
          ),
        );
      }

      Widget text(String t, {Color? color}) => FittedBox(
            fit: BoxFit.scaleDown,
            alignment: align,
            child: Text(t, maxLines: 1, style: kMono.copyWith(color: color ?? col, fontSize: size, fontWeight: weight)),
          );

      switch (c.id) {
        case 'ago':
          // Like the loop status: a dot, flashing bright when the reading is old.
          if (age == null) return text('No readings yet', color: kAmber);
          return Align(
            alignment: align,
            child: LoopBadge(age: age, late: stale, size: size, text: fmtAgo(age), color: col),
          );
        case 'loop':
          if (loopAge == null) return const SizedBox.shrink();
          return Align(alignment: align, child: LoopBadge(age: loopAge, late: loopAge.inMinutes >= s.integer('loopMin'), size: size));
        case 'name':
          final name = s.str('patientName').trim();
          if (name.isEmpty) return const SizedBox.shrink();
          return text(name);
        case 'clock':
          return text(fmtClock(now, s.flag('time24')));
        case 'bg':
          // Side by side (computer): value, arrow, then change over units; the
          // row is no taller than the number. Stacked (phone): arrow over change and units.
          final sideMode = s.integer('bgSide');
          final inRow = sideMode == 2 || (sideMode == 0 && wide);
          final lenSet = s.integer('arrowLen');
          final arrowLen = (lenSet <= 0 ? (wide ? 150 : 100) : lenSet) / 100.0;
          final valueStyle = kMono.copyWith(
            fontSize: size,
            height: inRow ? 0.86 : 1,
            fontWeight: weight,
            color: col,
            letterSpacing: -size * 0.02,
            decoration: stale && l != null ? TextDecoration.lineThrough : null,
          );
          final showArrow = l != null && s.flag('dayArrow');
          final showDelta = l != null && s.flag('dayBgDelta');
          final deltaText = Text(delta == null ? '' : fmtDelta(delta, mmol), style: kMono.copyWith(fontSize: size * 0.2, color: kText, height: 1.1));
          final unitText = Text(unitLabel(mmol), style: TextStyle(color: kMuted, fontSize: size * 0.14, height: 1.1));
          return FittedBox(
            fit: BoxFit.scaleDown,
            alignment: align,
            child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.center, children: [
              Text(l == null ? '---' : fmtBg(l.mg, mmol), style: valueStyle),
              if (inRow) ...[
                if (showArrow) ...[
                  SizedBox(width: size * 0.06),
                  ArrowIcon(direction: l.direction, size: size * 0.48, color: col, length: arrowLen),
                ],
                if (showDelta) ...[
                  SizedBox(width: size * 0.06),
                  Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [deltaText, unitText]),
                ],
              ] else if (showArrow || showDelta) ...[
                SizedBox(width: size * 0.095),
                Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  if (showArrow) ArrowIcon(direction: l.direction, size: size * 0.48, color: col, length: arrowLen),
                  if (showDelta) ...[deltaText, unitText],
                ]),
              ],
            ]),
          );
        case 'delta':
          return text(delta == null ? '' : '${fmtDelta(delta, mmol)} ${unitLabel(mmol)}');
        case 'iob':
          return pair('IOB', d?.iob == null ? '–' : '${d!.iob!.toStringAsFixed(2)}U');
        case 'cob':
          return pair('COB', d?.cob == null ? '–' : '${d!.cob!.round()}g');
        case 'basal':
          // Insulin suspended (the pump says so in Loop's last upload): yellow, bold.
          if (d?.pumpSuspended == true) {
            return pair('Basal', 'Suspended', labelColor: kYellow, valueColor: kYellow, strong: true);
          }
          var temp = (d?.basalMinLeft ?? 0) > 0;
          double? now = d?.basal;
          if (now == null || !temp) {
            // Loop's last status had no new temp basal: what is running now, from
            // the temp basals and the profile (like Nightscout).
            final t = DateTime.now();
            final segs = basalSegments(app.treatments, app.profiles, t.subtract(const Duration(hours: 6)), t);
            if (segs.isNotEmpty) {
              final last = segs.last;
              if (last.suspend && d?.pumpSuspended == false) {
                // A suspend whose end was never updated on the site, but the pump
                // says it was resumed: the scheduled basal is running.
                now = profileAt(app.profiles, t)?.basalAt(t);
                temp = false;
              } else if (last.suspend) {
                return pair('Basal', 'Suspended', labelColor: kYellow, valueColor: kYellow, strong: true);
              } else {
                now = last.rate;
                temp = last.temp;
              }
            }
          }
          final rate = now == null ? '–' : '${now.toStringAsFixed(2)}U/h';
          if (c.stack) return pair('Basal', rate, sub: temp && (d?.basalMinLeft ?? 0) > 0 ? 'Temp · ${d!.basalMinLeft!.round()} min' : (temp ? 'Temp' : null));
          return pair(temp ? 'Temp' : 'Basal', rate, labelColor: temp ? kAmber : null);
        case 'reservoir':
          if (d?.pumpSuspended == true) {
            return pair(c.stack ? 'Reservoir' : 'Res', d?.pumpHighlight ?? 'Insulin suspended',
                labelColor: kYellow, valueColor: kYellow, strong: true);
          }
          if (d?.pumpHighlight != null && d?.reservoir == null && d?.reservoirText == null) {
            return pair(c.stack ? 'Reservoir' : 'Res', d!.pumpHighlight!, valueColor: kAmber, strong: true);
          }
          return pair(c.stack ? 'Reservoir' : 'Res', reservoir());
        case 'battery':
          return pair(c.stack ? 'Pump battery' : 'Batt', battery());
        case 'bolus':
          return text(bolus == null ? 'No bolus in 24 h' : 'Bolus ${fmtU(bolus.insulin!)}U · ${fmtAgo(now.difference(bolus.t))}');
        case 'carbs':
          return text(carbs == null ? '' : 'Carbs ${carbs.carbs!.round()}g · ${fmtAgo(now.difference(carbs.t))}');
        case 'sensor':
          final warm = app.sensorWarmupLeft;
          if (warm != null) {
            return pair('Sensor', 'Warm-up ${warm.inMinutes + 1} min', labelColor: kAmber);
          }
          return pair('Sensor', ageOf(app.sensorStart));
        case 'cannula':
          return pair('Cannula', ageOf(app.siteChange));
        case 'phone':
          if (d?.phoneBattery == null && !c.box) return const SizedBox.shrink();
          final pct = d?.phoneBattery == null ? '–' : '${d!.phoneBattery}%';
          // Wi-Fi or mobile data, when Loop sends it (Monitor Glucose Loop build).
          final net = switch (d?.network) {
            'Wi-Fi' => Icons.wifi,
            'cellular' => Icons.signal_cellular_alt,
            _ => null,
          };
          // The phone name set in Loop (Services › Monitor Glucose), when it sends one.
          final who = d?.phoneName;
          if (c.box) return pair(who ?? 'Phone', pct, icon: net);
          return pair(who != null ? (c.stack ? 'Looping: $who' : 'Looping on $who') : (c.stack ? 'Looping phone' : 'Looping phone battery'), pct, icon: net);
        case 'ttir':
          // Time in range today since midnight (local time), or over the last
          // 24 h, as set; and in tight range when TTIR is on.
          final last24 = s.integer('tirPeriod') == 1;
          final since = last24 ? now.subtract(const Duration(hours: 24)) : DateTime(now.year, now.month, now.day);
          final when = last24 ? '24 h' : 'today';
          final day = app.entries.where((e) => !e.t.isBefore(since)).map((e) => e.mg).toList();
          if (day.isEmpty) return pair('TIR $when', '–');
          final lo = s.number('tirLo'), hi = s.number('tirHi'), th = s.number('ttirHi');
          final tir = (day.where((v) => v >= lo && v <= hi).length * 100 / day.length).round();
          if (!s.flag('ttirOn')) return pair('TIR $when', '$tir%');
          final ttir = (day.where((v) => v >= lo && v <= th).length * 100 / day.length).round();
          return pair('TIR · TTIR $when', '$tir% · $ttir%');
        case 'profile':
          final name = profileNameAt(app.treatments, app.profiles, now);
          return pair('Profile', name.isEmpty ? '–' : name);
        case 'today':
          return TodayTotals(size: size, color: col, bold: c.bold, align: align);
        case 'graph':
          return Container(
            padding: const EdgeInsets.fromLTRB(6, 8, 6, 6),
            decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(14), border: Border.all(color: kBorder)),
            child: Column(children: [
              Row(children: [
                for (final h in buttons)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: _RangeButton(label: '${h}h', selected: hours == h, short: wide, onTap: () => setState(() => _hours = h)),
                    ),
                  ),
              ]),
              const SizedBox(height: 6),
              if (widget.fill) Expanded(child: BgChart(hours: hours, height: null)) else BgChart(hours: hours, height: size),
            ]),
          );
      }
      return const SizedBox.shrink();
    }

    Widget cell(LineCfg c) {
      Widget w = content(c);
      if (c.box && c.id != 'graph') {
        w = Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
          decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(12), border: Border.all(color: kBorder)),
          child: Align(alignment: _align(c.align), child: w),
        );
      } else if (c.id != 'graph') {
        w = Align(alignment: _align(c.align), child: w);
      }
      if (widget.highlight == c.id) {
        w = DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(border: Border.all(color: kAccent, width: 2), borderRadius: BorderRadius.circular(6)),
          child: w,
        );
      }
      if (widget.onSelect != null) {
        w = GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => widget.onSelect!(c.id), child: w);
      }
      return w;
    }

    // Elements marked "same line as the one before" share a line. Lines are
    // worked out with hidden elements too, so hiding one doesn't move the others.
    final groups = <List<LineCfg>>[];
    for (final c in s.dayFor(wide)) {
      final canJoin = (c.join || c.under) && groups.isNotEmpty && c.id != 'graph' && groups.last.first.id != 'graph';
      if (canJoin) {
        groups.last.add(c);
      } else {
        groups.add([c]);
      }
    }
    for (final g in groups) {
      g.removeWhere((c) => !c.show);
    }
    // Patient name: shown in the middle of the top line (not a line of its own).
    LineCfg? nameCfg;
    for (final g in groups) {
      for (final c in g) {
        if (c.id == 'name') nameCfg = c;
      }
      g.removeWhere((c) => c.id == 'name');
    }
    final patient = s.str('patientName').trim();
    if (patient.isEmpty) nameCfg = null;
    groups.removeWhere((g) => g.isEmpty);
    if (widget.part == 1) groups.removeWhere((g) => g.first.id == 'graph');
    if (widget.part == 2) groups.removeWhere((g) => g.first.id != 'graph');

    final dimmed = s.flag('dimOn');
    final muted = s.flag('muted');
    final icons = Row(mainAxisSize: MainAxisSize.min, children: [
      IconButton(
        tooltip: dimmed ? 'Normal brightness' : 'Dim the screen',
        visualDensity: VisualDensity.compact,
        onPressed: widget.preview ? null : app.toggleDim,
        icon: Icon(dimmed ? Icons.brightness_4 : Icons.brightness_6_outlined, color: dimmed ? kAccent : kMuted),
      ),
      IconButton(
        tooltip: muted ? 'Sound is off: tap to turn alarm sounds on' : 'Mute alarm sounds',
        visualDensity: VisualDensity.compact,
        onPressed: widget.preview ? null : app.toggleMute,
        icon: Icon(muted ? Icons.notifications_off : Icons.notifications_outlined, color: muted ? kAmber : kMuted),
      ),
      IconButton(
        tooltip: 'Screen saver (alarms quiet, touch to come back)',
        visualDensity: VisualDensity.compact,
        onPressed: widget.preview ? null : app.startScreenSaver,
        icon: const Icon(Icons.screenshot_monitor_outlined, color: kMuted),
      ),
      IconButton(
        tooltip: 'Night view',
        visualDensity: VisualDensity.compact,
        onPressed: widget.preview ? null : app.openNight,
        icon: const Icon(Icons.bedtime_outlined, color: kMuted),
      ),
      IconButton(
        tooltip: 'Settings',
        visualDensity: VisualDensity.compact,
        onPressed: widget.preview ? null : () => Navigator.push(context, MaterialPageRoute(builder: (_) => const MenuScreen())),
        icon: const Icon(Icons.settings_outlined, color: kMuted),
      ),
    ]);

    Widget line(List<LineCfg> g, {bool first = false}) {
      // Elements marked "under the element before" share its spot, one above the other.
      final spots = <List<LineCfg>>[];
      for (final c in g) {
        if (c.under && spots.isNotEmpty) {
          spots.last.add(c);
        } else {
          spots.add([c]);
        }
      }
      final children = <Widget>[];
      // Top line: a fault ("No Internet", "Libre connection down"...) flashes in
      // the middle, between the reading age and the loop, 150 % of their size.
      final fs = first && !widget.preview ? app.faultStatus : null;
      final hasBanner = fs != null && !fs.isEmpty;
      final mid = spots.length >= 2 ? (spots.length + 1) ~/ 2 : spots.length;
      final bannerAt = hasBanner ? mid : -1;
      final nameAt = first && nameCfg != null ? mid : -1;
      final baseSize = g.map((c) => c.size).fold<double>(0, (a, b) => b > a ? b : a);
      Widget nameW() => Text(patient,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: Color(nameCfg!.color),
            fontSize: nameCfg.size,
            fontWeight: nameCfg.bold ? FontWeight.w700 : FontWeight.w500,
          ));
      for (var i = 0; i < spots.length; i++) {
        if (i == nameAt) {
          children.add(SizedBox(width: wide ? 10 : 6));
          children.add(Expanded(flex: 3, child: nameW()));
        }
        if (i == bannerAt) {
          children.add(SizedBox(width: wide ? 10 : 6));
          children.add(Expanded(flex: 3, child: FaultBanner(status: fs!, size: (baseSize <= 0 ? 16 : baseSize) * 1.5)));
        }
        if (i > 0) children.add(SizedBox(width: wide ? 10 : 6));
        final sp = spots[i];
        children.add(Expanded(
          flex: sp.first.flex,
          child: sp.length == 1
              ? cell(sp.first)
              : Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  for (var k = 0; k < sp.length; k++)
                    Padding(padding: EdgeInsets.only(top: k == 0 ? 0 : sp[k].space), child: cell(sp[k])),
                ]),
        ));
      }
      if (nameAt == spots.length) {
        children.add(SizedBox(width: wide ? 10 : 6));
        children.add(Expanded(flex: 3, child: nameW()));
      }
      if (bannerAt == spots.length) {
        children.add(SizedBox(width: wide ? 10 : 6));
        children.add(Expanded(flex: 3, child: FaultBanner(status: fs!, size: (baseSize <= 0 ? 16 : baseSize) * 1.5)));
      }
      if (first) children.add(icons);
      return Padding(
        padding: EdgeInsets.only(top: g.first.space),
        child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: children),
      );
    }

    final problem = app.error ?? app.feedProblem;
    final errorBox = problem == null || widget.preview
        ? null
        : Container(
            margin: const EdgeInsets.only(top: 4),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: const Color(0xFF2A1F0E), borderRadius: BorderRadius.circular(10)),
            child: Row(children: [
              const Icon(Icons.warning_amber_rounded, color: kAmber, size: 18),
              const SizedBox(width: 8),
              Expanded(child: Text(problem, style: const TextStyle(color: kAmber, fontSize: 13))),
            ]),
          );

    final rows = <Widget>[];
    var filled = false;
    // The top line (reading age, fault, loop, buttons): the first line that is
    // not just the patient name.
    var topIdx = groups.indexWhere((g) => !(g.length == 1 && g.first.id == 'name'));
    if (topIdx < 0) topIdx = 0;
    for (var gi = 0; gi < groups.length; gi++) {
      final g = groups[gi];
      if (widget.fill && !filled && g.first.id == 'graph') {
        // The graph stretches into the free height (at least 180 px).
        filled = true;
        rows.add(Expanded(
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 180),
            child: Padding(padding: EdgeInsets.only(top: g.first.space), child: cell(g.first)),
          ),
        ));
        continue;
      }
      rows.add(line(g, first: gi == topIdx && widget.part != 2));
      if (gi == topIdx && errorBox != null && widget.part != 2) rows.add(errorBox);
    }
    if (groups.isEmpty && widget.part != 2) rows.add(Align(alignment: Alignment.centerRight, child: icons));
    return Column(
      mainAxisSize: filled ? MainAxisSize.max : MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: rows,
    );
  }
}

class _RangeButton extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool short;
  const _RangeButton({required this.label, required this.selected, required this.onTap, this.short = false});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: selected ? const Color(0xFF12303D) : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: selected ? kAccent : kBorder),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: SizedBox(
            height: short ? 30 : 38,
            child: Center(
              child: Text(label, style: TextStyle(color: selected ? kText : kMuted, fontSize: 14, fontWeight: selected ? FontWeight.w600 : FontWeight.w400)),
            ),
          ),
        ),
      ),
    );
  }
}

/// The fault message in the middle of the top line. A fault flashes in bright
/// red-amber; "Backup CGM" alone (Loop reads from your own server) stays steady.
class FaultBanner extends StatefulWidget {
  final FaultStatus status;
  final double size;
  const FaultBanner({super.key, required this.status, required this.size});
  @override
  State<FaultBanner> createState() => _FaultBannerState();
}

class _FaultBannerState extends State<FaultBanner> with SingleTickerProviderStateMixin {
  late final AnimationController _blink = AnimationController(vsync: this, duration: const Duration(milliseconds: 600));

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant FaultBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final flash = widget.status.fault != null;
    if (flash && !_blink.isAnimating) _blink.repeat(reverse: true);
    if (!flash) {
      _blink.stop();
      _blink.value = 1;
    }
  }

  @override
  void dispose() {
    _blink.dispose();
    super.dispose();
  }

  /// The largest font size up to [max] at which [text] fits [width] in 2 lines.
  static double _fit(String text, double max, double width, FontWeight w) {
    var size = max;
    while (size > 10) {
      final tp = TextPainter(
        text: TextSpan(text: text, style: TextStyle(fontSize: size, fontWeight: w)),
        maxLines: 2,
        textDirection: TextDirection.ltr,
        textAlign: TextAlign.center,
      )..layout(maxWidth: width);
      if (!tp.didExceedMaxLines && tp.width <= width) break;
      size -= 1;
    }
    return size;
  }

  @override
  Widget build(BuildContext context) {
    const faultColor = Color(0xFFFF5A3C);
    final st = widget.status;
    return LayoutBuilder(builder: (context, box) {
      final width = box.maxWidth.isFinite ? box.maxWidth : 300.0;
      final backupSize = _fit('BACKUP CGM', st.fault == null ? widget.size : widget.size * 0.55, width, FontWeight.w700);
      final backup = Text(
        'BACKUP CGM',
        maxLines: 1,
        textAlign: TextAlign.center,
        style: TextStyle(color: kAccent, fontSize: backupSize, fontWeight: FontWeight.w700, letterSpacing: 0.5),
      );
      Widget body;
      if (st.fault == null) {
        body = backup;
      } else {
        final size = _fit(st.fault!, widget.size, width, FontWeight.w800);
        body = Column(mainAxisSize: MainAxisSize.min, children: [
          FadeTransition(
            opacity: Tween<double>(begin: 0.2, end: 1.0).animate(_blink),
            child: Text(
              st.fault!,
              maxLines: 2,
              textAlign: TextAlign.center,
              style: TextStyle(color: faultColor, fontSize: size, fontWeight: FontWeight.w800, height: 1.05),
            ),
          ),
          if (st.onBackup) backup,
        ]);
      }
      return Semantics(
        liveRegion: true,
        label: [if (st.fault != null) st.fault!, if (st.onBackup) 'Loop is using the backup CGM'].join('. '),
        child: ExcludeSemantics(child: Center(child: body)),
      );
    });
  }
}

/// "Loop 3 min" above the glucose value. When the loop is late it turns
/// bright amber and flashes.
class LoopBadge extends StatefulWidget {
  final Duration age;
  final bool late;
  final double size;
  final String? text; // instead of "Loop 3 min"
  final Color color; // text colour while on time
  const LoopBadge({super.key, required this.age, required this.late, this.size = 13, this.text, this.color = kMuted});
  @override
  State<LoopBadge> createState() => _LoopBadgeState();
}

class _LoopBadgeState extends State<LoopBadge> with SingleTickerProviderStateMixin {
  late final AnimationController _blink = AnimationController(vsync: this, duration: const Duration(milliseconds: 600));

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant LoopBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    if (widget.late && !_blink.isAnimating) {
      _blink.repeat(reverse: true);
    } else if (!widget.late && _blink.isAnimating) {
      _blink.stop();
      _blink.value = 1;
    }
    if (!widget.late) _blink.value = 1;
  }

  @override
  void dispose() {
    _blink.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const bright = Color(0xFFFFB020);
    final text = Row(mainAxisSize: MainAxisSize.min, children: [
      Container(
        width: widget.size * (widget.late ? 0.75 : 0.6),
        height: widget.size * (widget.late ? 0.75 : 0.6),
        decoration: BoxDecoration(color: widget.late ? bright : kAccent, shape: BoxShape.circle),
      ),
      const SizedBox(width: 6),
      Text(
        widget.text ?? 'Loop ${fmtAge(widget.age)}',
        style: TextStyle(
          color: widget.late ? bright : widget.color,
          fontSize: widget.size * (widget.late ? 1.15 : 1.0),
          fontWeight: widget.late ? FontWeight.w700 : FontWeight.w400,
        ),
      ),
    ]);
    if (!widget.late) return text;
    return FadeTransition(opacity: Tween<double>(begin: 0.25, end: 1.0).animate(_blink), child: text);
  }
}


/// Today so far (since midnight): carbs, boluses, basal, total insulin, and the
/// carb ratio and sensitivity they work out to, next to the profile's values.
class TodayTotals extends StatelessWidget {
  final double size;
  final Color color;
  final bool bold;
  final Alignment align;
  const TodayTotals({super.key, required this.size, required this.color, this.bold = false, this.align = Alignment.center});

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final midnight = DateTime(now.year, now.month, now.day);
    final t = insulinTotals(app.treatments, app.profiles, midnight, now);
    final p = profileAt(app.profiles, now);
    final mmol = app.mmol;
    String isf(double mgPerU) => mmol ? (mgPerU / mgPerMmol).toStringAsFixed(1) : mgPerU.round().toString();
    final unit = mmol ? 'mmol/L/U' : 'mg/dL/U';
    final items = <(String, String)>[
      ('Carbs', '${t.carbs.round()} g'),
      ('Bolus', '${fmtU(_r1(t.bolus))} U${t.autoBolus > 0 ? ' (auto ${fmtU(_r1(t.autoBolus))})' : ''}'),
      ('Base basal', '${fmtU(_r1(t.baseBasal))} U'),
      ('Basal', '${fmtU(_r1(t.totalBasal))} U'),
      ('Total', '${fmtU(_r1(t.total))} U'),
      if (t.icrManual != null) ('ICR', '1:${t.icrManual!.toStringAsFixed(1)}${t.icrAll != null && t.autoBolus > 0 ? ' (all 1:${t.icrAll!.toStringAsFixed(1)})' : ''}'),
      if (t.isfRule != null && t.hours >= 6) ('ISF est.', '${isf(t.isfRule!)} $unit'),
      if (p?.carbRatioAt(now) != null) ('Profile ICR', '1:${fmtU(p!.carbRatioAt(now)!)}'),
      if (p?.sensAt(now) != null) ('Profile ISF', isf(p!.sensAt(now)!)),
    ];
    final value = kMono.copyWith(color: color, fontSize: size, fontWeight: bold ? FontWeight.w600 : FontWeight.w400);
    final label = TextStyle(color: kMuted, fontSize: size * 0.85);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
      Text('Today so far', style: TextStyle(color: kMuted, fontSize: size * 0.85, fontWeight: FontWeight.w600)),
      SizedBox(height: size * 0.3),
      Wrap(
        alignment: align.x < 0 ? WrapAlignment.start : (align.x > 0 ? WrapAlignment.end : WrapAlignment.center),
        spacing: size * 1.2,
        runSpacing: size * 0.35,
        children: [
          for (final it in items)
            Text.rich(TextSpan(children: [
              TextSpan(text: '${it.$1} ', style: label),
              TextSpan(text: it.$2, style: value),
            ])),
        ],
      ),
    ]);
  }

  static double _r1(double v) => (v * 10).round() / 10;
}
