import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../activity/last_activity.dart';
import '../design/motion.dart';
import '../design/palette.dart';
import '../settings/clipboard_pause.dart';
import '../shared/relay_connection.dart';
import '../shared/wire.dart';

/// The paired operational surface: sync truth, one explicit file action, and
/// the latest activity. Pairing and setup recovery stay outside this surface.
class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.connectionStatus,
    this.relayHealth,
    this.laptopTelemetry,
    this.lastActivity,
    this.clipboardPause = const PhoneClipboardPause.off(),
    required this.onOpenFiles,
    required this.onOpenSettings,
    required this.onOpenRecentActivity,
    required this.onOpenConnectionDetails,
    required this.onSendClipboard,
    this.setupBannerLabel,
    this.onOpenSetup,
    this.mirroring,
    this.onToggleMirror,
  });

  final ConnectionStatus connectionStatus;
  final RelayHealth? relayHealth;

  /// The laptop's latest reading. A new one lands every five seconds, so only
  /// the telemetry section listens to it.
  final ValueListenable<LaptopTelemetry?>? laptopTelemetry;
  final LastActivity? lastActivity;
  final PhoneClipboardPause clipboardPause;
  final VoidCallback onOpenFiles;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenRecentActivity;
  final VoidCallback onOpenConnectionDetails;
  final VoidCallback onSendClipboard;
  final String? setupBannerLabel;
  final VoidCallback? onOpenSetup;

  /// Whether the phone screen is on the laptop now. The mirror control is
  /// hidden when [onToggleMirror] is null.
  final ValueListenable<bool>? mirroring;
  final VoidCallback? onToggleMirror;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final _clock = _HomeClock();
  late bool _inForeground = _showsApp(WidgetsBinding.instance.lifecycleState);
  bool _onTop = true;

  // Inactive still shows the app (notification shade, split screen).
  static bool _showsApp(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Off under an opaque route. Coming back rebuilds this screen, which reads
    // the time afresh.
    _onTop = TickerMode.valuesOf(context).enabled;
    _clock.running = _onTop && _inForeground;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasInForeground = _inForeground;
    _inForeground = _showsApp(state);
    _clock.running = _onTop && _inForeground;
    if (_inForeground && !wasInForeground) _clock.tick();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final HomeScreen(
      :connectionStatus,
      :relayHealth,
      :laptopTelemetry,
      :lastActivity,
      :clipboardPause,
      :onOpenFiles,
      :onOpenSettings,
      :onOpenRecentActivity,
      :onOpenConnectionDetails,
      :onSendClipboard,
      :setupBannerLabel,
      :onOpenSetup,
      :mirroring,
      :onToggleMirror,
    ) = widget;
    final connected = connectionStatus == ConnectionStatus.connected;
    final expanded = MediaQuery.sizeOf(context).width >= 600;

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        title: Row(
          children: [
            Image.asset(
              'assets/icon/icon-legacy.png',
              width: 28,
              height: 28,
              // The file is 1024 px square, 4 MB once decoded.
              cacheWidth: (28 * MediaQuery.devicePixelRatioOf(context)).round(),
              fit: BoxFit.contain,
            ),
            const SizedBox(width: 10),
            const Text('Vidyut'),
          ],
        ),
        actions: [
          if (!expanded)
            _HomeAppBarAction(
              tooltip: 'Files',
              icon: Icons.folder_outlined,
              onPressed: onOpenFiles,
            ),
          _HomeAppBarAction(
            tooltip: 'Settings',
            icon: Icons.settings_outlined,
            onPressed: onOpenSettings,
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final content = ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              children: [
                _Watch(
                  listenable: _clock,
                  select: () => clipboardPause.activeAt(DateTime.now()),
                  builder: (context, phonePaused) => _SyncStatusPanel(
                    state: _HomeSyncState.from(
                      connectionStatus: connectionStatus,
                      relayHealth: relayHealth,
                      clipboardPause: clipboardPause,
                      phonePaused: phonePaused,
                      formatTime: (time) => MaterialLocalizations.of(
                        context,
                      ).formatTimeOfDay(TimeOfDay.fromDateTime(time)),
                      scheme: Theme.of(context).colorScheme,
                      statusColors: VidyutStatusColors.of(context),
                    ),
                    onTap: onOpenConnectionDetails,
                  ),
                ),
                const SizedBox(height: 10),
                // Files has its own entry in the nav, so the one action Home
                // keeps is the one with no other way in: send what is copied.
                FilledButton.icon(
                  onPressed: onSendClipboard,
                  icon: const Icon(Icons.content_paste_go_outlined),
                  label: const Text('Send clipboard or link'),
                ),
                if (onToggleMirror != null && mirroring != null) ...[
                  const SizedBox(height: 10),
                  _HomeMirrorControl(
                    mirroring: mirroring,
                    onToggle: onToggleMirror,
                  ),
                ],
                const SizedBox(height: 12),
                if (laptopTelemetry != null)
                  _Watch(
                    listenable: Listenable.merge([_clock, laptopTelemetry]),
                    select: () => (
                      laptopTelemetry.value,
                      _isStale(laptopTelemetry.value),
                    ),
                    builder: (context, reading) => reading.$1 == null
                        ? const SizedBox.shrink()
                        : _LaptopTelemetrySection(
                            telemetry: reading.$1,
                            isStale: !connected || reading.$2,
                            connected: connected,
                          ),
                  ),
                const SizedBox(height: 12),
                _Watch(
                  listenable: _clock,
                  select: () => _activityLabel(lastActivity),
                  builder: (context, label) => _LatestActivitySection(
                    activity: lastActivity,
                    label: label,
                    onTap: onOpenRecentActivity,
                  ),
                ),
                if (setupBannerLabel != null && onOpenSetup != null) ...[
                  const SizedBox(height: 10),
                  _HomeSetupBanner(label: setupBannerLabel, onTap: onOpenSetup),
                ],
                if (constraints.maxWidth >= 600) const SizedBox(height: 8),
              ],
            );
            final constrainedContent = Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: content,
              ),
            );
            if (!expanded) return constrainedContent;
            return Row(
              children: [
                NavigationRail(
                  selectedIndex: 0,
                  onDestinationSelected: (index) {
                    if (index == 1) onOpenFiles();
                  },
                  labelType: NavigationRailLabelType.all,
                  groupAlignment: -0.8,
                  destinations: const [
                    NavigationRailDestination(
                      icon: Icon(Icons.home_outlined),
                      selectedIcon: Icon(Icons.home),
                      label: Text('Home'),
                    ),
                    NavigationRailDestination(
                      icon: Icon(Icons.folder_outlined),
                      selectedIcon: Icon(Icons.folder),
                      label: Text('Files'),
                    ),
                  ],
                ),
                const VerticalDivider(width: 1),
                Expanded(child: constrainedContent),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Ticks every five seconds while the screen is in front of someone, for the
/// parts that change as time passes. The foreground service keeps the process
/// alive, so a timer left running would keep waking the phone all day.
class _HomeClock extends ChangeNotifier {
  Timer? _timer;

  set running(bool value) {
    if (value == (_timer != null)) return;
    _timer?.cancel();
    _timer = value
        ? Timer.periodic(const Duration(seconds: 5), (_) => tick())
        : null;
  }

  void tick() => notifyListeners();

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

/// Rebuilds [builder] when [select] gives a new answer, not each time
/// [listenable] speaks up.
class _Watch<T> extends StatefulWidget {
  const _Watch({
    required this.listenable,
    required this.select,
    required this.builder,
  });

  final Listenable listenable;
  final T Function() select;
  final Widget Function(BuildContext context, T value) builder;

  @override
  State<_Watch<T>> createState() => _WatchState<T>();
}

class _WatchState<T> extends State<_Watch<T>> {
  late T _value = widget.select();

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_check);
  }

  @override
  void didUpdateWidget(_Watch<T> old) {
    super.didUpdateWidget(old);
    old.listenable.removeListener(_check);
    widget.listenable.addListener(_check);
    _value = widget.select();
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_check);
    super.dispose();
  }

  void _check() {
    final next = widget.select();
    if (next != _value) setState(() => _value = next);
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _value);
}

bool _isStale(LaptopTelemetry? telemetry) =>
    telemetry == null ||
    DateTime.now().millisecondsSinceEpoch - telemetry.ts > 10000;

String _activityLabel(LastActivity? activity) => activity == null
    ? 'Send a file or copy something to get started.'
    : activity.outcome == ActivityOutcome.failed
    ? 'Failed: ${activity.describe()}'
    : activity.describe();

class _LaptopTelemetrySection extends StatelessWidget {
  const _LaptopTelemetrySection({
    required this.telemetry,
    required this.isStale,
    required this.connected,
  });

  final LaptopTelemetry? telemetry;
  final bool isStale;
  final bool connected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    String resolveValue(String text, Object? metric) {
      if (isStale || metric == null) return 'Unavailable';
      return text;
    }

    String resolveDetail(String detail, Object? metric) {
      if (!connected) {
        return 'Laptop disconnected';
      }
      if (isStale || metric == null) return 'Unavailable';
      return detail;
    }

    final batteryCard = _TelemetryCard(
      key: const Key('telemetry-battery'),
      icon: Icons.battery_full_outlined,
      label: 'Battery',
      value: resolveValue(
        _percent(telemetry?.batteryPercent),
        telemetry?.batteryPercent,
      ),
      detail: resolveDetail(
        _batteryState(telemetry?.batteryState),
        telemetry?.batteryState,
      ),
      color: theme.colorScheme.primary,
    );

    final tempCard = _TelemetryCard(
      key: const Key('telemetry-temp'),
      icon: Icons.thermostat_outlined,
      label: 'CPU temperature',
      value: resolveValue(
        _temp(telemetry?.cpuTemperatureCelsius),
        telemetry?.cpuTemperatureCelsius,
      ),
      detail: resolveDetail(
        _temperatureState(telemetry?.cpuTemperatureCelsius),
        telemetry?.cpuTemperatureCelsius,
      ),
      color: _temperatureColor(
        theme,
        isStale ? null : telemetry?.cpuTemperatureCelsius,
      ),
    );

    final memoryCard = _TelemetryCard(
      key: const Key('telemetry-memory'),
      icon: Icons.memory_outlined,
      progress: isStale
          ? null
          : _ratioValue(
              telemetry?.memoryUsedBytes,
              telemetry?.memoryTotalBytes,
            ),
      label: 'Memory',
      value: resolveValue(
        _usageValue(telemetry?.memoryUsedBytes, telemetry?.memoryTotalBytes),
        telemetry?.memoryUsedBytes,
      ),
      detail: resolveDetail(
        _usageDetail(telemetry?.memoryUsedBytes, telemetry?.memoryTotalBytes),
        telemetry?.memoryUsedBytes,
      ),
      color: theme.colorScheme.primary,
    );

    final storageCard = _TelemetryCard(
      key: const Key('telemetry-storage'),
      icon: Icons.storage_outlined,
      progress: isStale
          ? null
          : _ratioValue(
              telemetry?.storageUsedBytes,
              telemetry?.storageTotalBytes,
            ),
      label: 'Storage',
      value: resolveValue(
        _usageValue(telemetry?.storageUsedBytes, telemetry?.storageTotalBytes),
        telemetry?.storageUsedBytes,
      ),
      detail: resolveDetail(
        _usageDetail(telemetry?.storageUsedBytes, telemetry?.storageTotalBytes),
        telemetry?.storageUsedBytes,
      ),
      // Storage is a primary metric; use the readable brand role instead of
      // the pale secondary/petal role, which is reserved for containers.
      color: theme.colorScheme.primary,
    );

    final cpuCard = _TelemetryCard(
      key: const Key('telemetry-cpu'),
      icon: Icons.developer_board_outlined,
      label: 'CPU usage',
      value: resolveValue(
        telemetry?.cpuUsagePercent == null
            ? 'Unavailable'
            : '${telemetry!.cpuUsagePercent!.round()}%',
        telemetry?.cpuUsagePercent,
      ),
      detail: resolveDetail(
        _cpuState(telemetry?.cpuUsagePercent),
        telemetry?.cpuUsagePercent,
      ),
      color: _cpuColor(theme, isStale ? null : telemetry?.cpuUsagePercent),
    );

    Widget metricRow(List<_TelemetryCard> cards) {
      final children = <Widget>[];
      for (var i = 0; i < cards.length; i++) {
        if (i > 0) children.add(const SizedBox(width: 8));
        children.add(Expanded(child: cards[i]));
      }
      // IntrinsicHeight plus stretch holds each row to one height, so tiles
      // with a progress bar line up with each other instead of centre-floating
      // against a shorter neighbour.
      return IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      );
    }

    final headline = _TelemetryHeadline.from(
      connected: connected,
      isStale: isStale,
      telemetry: telemetry,
      scheme: theme.colorScheme,
      statusColors: VidyutStatusColors.of(context),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Card(
          color: theme.colorScheme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: theme.colorScheme.outlineVariant),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
            child: Column(
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Laptop telemetry',
                    style: theme.textTheme.titleLarge,
                  ),
                ),
                const SizedBox(height: 16),
                Container(
                  width: 104,
                  height: 104,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.secondaryContainer,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.laptop_mac_outlined,
                    size: 56,
                    color: theme.colorScheme.primary,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  headline.title,
                  style: theme.textTheme.titleLarge,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 4),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(headline.icon, size: 16, color: headline.color),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        headline.detail,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                // Two rows. Memory and storage carry the most information, so
                // they take the roomier two-across row; battery, CPU
                // temperature and CPU usage are each a single number, so they
                // share the three-across row beneath. ADR 0015.
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    metricRow([memoryCard, storageCard]),
                    const SizedBox(height: 8),
                    metricRow([batteryCard, tempCard, cpuCard]),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _TelemetryCard extends StatelessWidget {
  const _TelemetryCard({
    super.key,
    required this.icon,
    this.progress,
    required this.label,
    required this.value,
    required this.detail,
    required this.color,
  });

  final String label;
  final IconData icon;
  final double? progress;
  final String value;
  final String detail;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      label: '$label: $value, $detail',
      child: Card(
        margin: EdgeInsets.zero,
        color: theme.colorScheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 24, color: color),
              const SizedBox(height: 8),
              Text(
                label,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                value,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: color,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                detail,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontSize: 11,
                ),
              ),
              if (progress != null) ...[
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: LinearProgressIndicator(
                    minHeight: 6,
                    value: progress,
                    backgroundColor: theme.colorScheme.surfaceContainerHighest,
                    color: color,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

String _percent(double? value) =>
    value == null ? 'Unavailable' : '${value.round()}%';
String _temp(double? value) =>
    value == null ? 'Unavailable' : '${value.toStringAsFixed(1)}°C';
String _batteryState(String? value) => switch (value) {
  'charging' => 'Charging',
  'plugged_in' => 'Plugged in',
  'on_battery' => 'On battery',
  _ => 'Unavailable',
};
String _bytes(int? used) => used == null
    ? 'Unavailable'
    : '${(used / 1073741824).toStringAsFixed(1)} GB';
String _usageValue(int? used, int? total) =>
    used == null || total == null || total <= 0
    ? 'Unavailable'
    : '${_bytes(used)} / ${_bytes(total)}';
String _ratio(int? used, int? total) =>
    used == null || total == null || total == 0
    ? 'Unavailable'
    : '${(used / total * 100).round()}% used';
String _usageDetail(int? used, int? total) =>
    used == null || total == null || total <= 0
    ? 'Unavailable'
    : '${_ratio(used, total)} • ${_bytes((total - used).clamp(0, total))} free';
double? _ratioValue(int? used, int? total) =>
    used == null || total == null || total == 0
    ? null
    : (used / total).clamp(0, 1);
String _cpuState(double? value) => value == null
    ? 'Unavailable'
    : value < 50
    ? 'Low'
    : value <= 80
    ? 'Moderate'
    : 'High';
String _temperatureState(double? value) => value == null
    ? 'Unavailable'
    : value >= 82
    ? 'Critical'
    : value >= 70
    ? 'Warning'
    : 'Normal';
Color _cpuColor(ThemeData theme, double? value) => value == null
    ? theme.colorScheme.onSurfaceVariant
    : value > 80
    ? theme.colorScheme.error
    : value >= 50
    ? theme.colorScheme.tertiary
    : theme.colorScheme.primary;
Color _temperatureColor(ThemeData theme, double? value) => value == null
    ? theme.colorScheme.onSurfaceVariant
    : value >= 82
    ? theme.colorScheme.error
    : value >= 70
    ? theme.colorScheme.tertiary
    : theme.colorScheme.primary;

class _TelemetryHeadline {
  const _TelemetryHeadline({
    required this.title,
    required this.detail,
    required this.icon,
    required this.color,
  });

  final String title;
  final String detail;
  final IconData icon;
  final Color color;

  factory _TelemetryHeadline.from({
    required bool connected,
    required bool isStale,
    required LaptopTelemetry? telemetry,
    required ColorScheme scheme,
    required VidyutStatusColors statusColors,
  }) {
    if (!connected) {
      return _TelemetryHeadline(
        title: 'Laptop disconnected',
        detail: 'Telemetry pauses until it reconnects.',
        icon: Icons.cloud_off_outlined,
        color: scheme.error,
      );
    }
    if (isStale) {
      return _TelemetryHeadline(
        title: 'Telemetry unavailable',
        detail: 'Waiting for a fresh reading.',
        icon: Icons.sync_outlined,
        color: scheme.onSurfaceVariant,
      );
    }

    final temp = telemetry?.cpuTemperatureCelsius;
    final cpu = telemetry?.cpuUsagePercent;
    if (_temperatureState(temp) == 'Critical') {
      return _TelemetryHeadline(
        title: 'CPU is too hot',
        detail: '${_temp(temp)}. The laptop may slow down.',
        icon: Icons.warning_amber_rounded,
        color: scheme.error,
      );
    }
    if (cpu != null && _cpuState(cpu) == 'High') {
      return _TelemetryHeadline(
        title: 'CPU is under load',
        detail: '${cpu.round()}% in use.',
        icon: Icons.warning_amber_rounded,
        color: scheme.error,
      );
    }
    if (_temperatureState(temp) == 'Warning') {
      return _TelemetryHeadline(
        title: 'CPU is warm',
        detail: '${_temp(temp)}.',
        icon: Icons.warning_amber_rounded,
        color: statusColors.warning,
      );
    }

    return _TelemetryHeadline(
      title: 'Readings look normal',
      detail: 'Live from the laptop.',
      icon: Icons.check_circle,
      color: statusColors.success,
    );
  }
}

class _HomeAppBarAction extends StatelessWidget {
  const _HomeAppBarAction({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon, size: 22),
      style: IconButton.styleFrom(
        minimumSize: const Size(48, 48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
  }
}

class _HomeSyncState {
  const _HomeSyncState({
    required this.label,
    required this.description,
    required this.icon,
    required this.color,
    required this.containerColor,
    required this.searching,
  });

  final String label;
  final String description;
  final IconData icon;
  final Color color;
  final Color containerColor;
  final bool searching;

  factory _HomeSyncState.from({
    required ConnectionStatus connectionStatus,
    required RelayHealth? relayHealth,
    required PhoneClipboardPause clipboardPause,
    required bool phonePaused,
    required String Function(DateTime time) formatTime,
    required ColorScheme scheme,
    required VidyutStatusColors statusColors,
  }) {
    if (connectionStatus == ConnectionStatus.connected) {
      if (relayHealth == null) {
        return _HomeSyncState(
          label: 'Checking sync',
          description: 'Checking the laptop clipboard connection.',
          icon: Icons.sync_outlined,
          color: scheme.primary,
          containerColor: scheme.primaryContainer,
          searching: true,
        );
      }
      if (relayHealth.degraded) {
        return _HomeSyncState(
          label: 'Sync needs attention',
          description:
              'Connected, but automatic clipboard sync needs recovery.',
          icon: Icons.sync_problem_outlined,
          color: statusColors.warning,
          containerColor: statusColors.warningContainer,
          searching: false,
        );
      }
      // Degraded outranks paused: recovery needs doing either way.
      if (phonePaused || relayHealth.clipboardPaused) {
        final until = phonePaused
            ? clipboardPause.until
            : relayHealth.clipboardPausedUntil;
        final where = phonePaused ? 'this phone' : 'the laptop';
        return _HomeSyncState(
          label: 'Sync paused',
          description: until == null
              ? 'Clipboard sync is paused on $where until you resume it. '
                    'Files still move.'
              : 'Clipboard sync is paused on $where until '
                    '${formatTime(until)}. Files still move.',
          icon: Icons.pause_circle_outline,
          color: statusColors.warning,
          containerColor: statusColors.warningContainer,
          searching: false,
        );
      }
      return _HomeSyncState(
        label: 'Ready',
        description: 'Automatic clipboard sync is ready between your devices.',
        icon: Icons.sync_outlined,
        color: statusColors.success,
        containerColor: statusColors.successContainer,
        searching: false,
      );
    }

    if (connectionStatus == ConnectionStatus.searching) {
      return _HomeSyncState(
        label: 'Searching',
        description: 'Looking for your laptop on the local network.',
        icon: Icons.wifi_find_outlined,
        color: scheme.primary,
        containerColor: scheme.primaryContainer,
        searching: true,
      );
    }

    return _HomeSyncState(
      label: 'Offline',
      description:
          "Can't reach your laptop right now. Vidyut will reconnect automatically.",
      icon: Icons.cloud_off_outlined,
      color: scheme.error,
      containerColor: scheme.secondaryContainer,
      searching: false,
    );
  }
}

class _SyncStatusPanel extends StatelessWidget {
  const _SyncStatusPanel({required this.state, required this.onTap});

  final _HomeSyncState state;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);

    return Semantics(
      button: true,
      container: true,
      excludeSemantics: true,
      label: '${state.label}. ${state.description}',
      onTap: onTap,
      child: Material(
        color: Theme.of(context).colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                _StatusGlyph(
                  state: state,
                  animate:
                      state.searching &&
                      !disableAnimations &&
                      Motion.loopsEnabled,
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(state.label, style: textTheme.titleLarge),
                      const SizedBox(height: 2),
                      Text(
                        state.description,
                        style: textTheme.bodyMedium?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.chevron_right, color: state.color),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StatusGlyph extends StatelessWidget {
  const _StatusGlyph({required this.state, required this.animate});

  final _HomeSyncState state;
  final bool animate;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 52,
      height: 52,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: state.containerColor,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Icon(state.icon, size: 26, color: state.color),
            if (animate &&
                Motion.loopsEnabled &&
                !MediaQuery.disableAnimationsOf(context))
              Positioned(
                right: 6,
                top: 6,
                child: _SearchDot(color: state.color),
              ),
          ],
        ),
      ),
    );
  }
}

class _SearchDot extends StatefulWidget {
  const _SearchDot({required this.color});

  final Color color;

  @override
  State<_SearchDot> createState() => _SearchDotState();
}

class _SearchDotState extends State<_SearchDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: Tween<double>(begin: 0.35, end: 1).animate(_controller),
      child: DecoratedBox(
        decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
        child: const SizedBox(width: 8, height: 8),
      ),
    );
  }
}

class _LatestActivitySection extends StatelessWidget {
  const _LatestActivitySection({
    required this.activity,
    required this.label,
    required this.onTap,
  });

  final LastActivity? activity;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Semantics(
      button: true,
      container: true,
      excludeSemantics: true,
      label: 'Latest activity. $label',
      onTap: onTap,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Latest activity', style: textTheme.titleMedium),
                const SizedBox(height: 8),
                _ActivityRow(activity: activity, label: label),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Starts the phone screen on the laptop, or shows that it is running with a
/// Stop. Home is where people look first, so the way in lives here too.
class _HomeMirrorControl extends StatelessWidget {
  const _HomeMirrorControl({required this.mirroring, required this.onToggle});

  final ValueListenable<bool> mirroring;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: mirroring,
      builder: (context, on, _) {
        if (!on) {
          return OutlinedButton.icon(
            onPressed: onToggle,
            icon: const Icon(Icons.cast),
            label: const Text('Show phone screen on laptop'),
          );
        }
        final scheme = Theme.of(context).colorScheme;
        return Material(
          color: scheme.secondaryContainer,
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 4, 4),
            child: Row(
              children: [
                Icon(Icons.cast_connected, size: 20, color: scheme.primary),
                const SizedBox(width: 10),
                const Expanded(child: Text('Mirroring to laptop')),
                TextButton(onPressed: onToggle, child: const Text('Stop')),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _HomeSetupBanner extends StatelessWidget {
  const _HomeSetupBanner({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.secondaryContainer,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Icon(Icons.tune, size: 20, color: scheme.primary),
              const SizedBox(width: 10),
              Expanded(child: Text(label)),
              Icon(Icons.chevron_right, size: 20, color: scheme.primary),
            ],
          ),
        ),
      ),
    );
  }
}

class _ActivityRow extends StatelessWidget {
  const _ActivityRow({required this.activity, required this.label});

  final LastActivity? activity;
  final String label;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final hasActivity = activity != null;
    final failed = hasActivity && activity!.outcome == ActivityOutcome.failed;
    final icon = !hasActivity
        ? Icons.history_outlined
        : failed
        ? Icons.error_outline
        : activity!.direction == ActivityDirection.received
        ? Icons.call_received_outlined
        : Icons.call_made_outlined;
    final scheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: failed ? scheme.errorContainer : scheme.primaryContainer,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Icon(
                  icon,
                  size: 20,
                  color: failed ? scheme.error : scheme.primary,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(child: Text(label, style: textTheme.bodyMedium)),
            if (hasActivity) ...[
              const SizedBox(width: 8),
              Icon(
                Icons.chevron_right,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
