import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:vidyut_files/vidyut_files.dart';

import '../debug/debug_log.dart';
import '../design/palette.dart';
import '../shared/file_kind.dart';
import '../shared/middle_ellipsis_text.dart';
import 'phone_transfer_sender.dart';
import 'transfer_file_actions.dart';
import 'transfer_files_thumbnail.dart';
import 'transfer_history.dart';

part 'transfer_files_widgets.dart';

typedef _RowFilter = bool Function(PhoneTransferBatch batch);

class TransferFilesScreen extends StatefulWidget {
  const TransferFilesScreen({
    super.key,
    required this.history,
    required this.sender,
    this.onOpenSettings,
    this.onOpenHome,
    this.onOpenFile,
    this.onShareFile,
    this.onSendAgain,
    this.canUseFileAction,
    this.onBrowseLaptop,
  });

  final TransferHistoryRepository history;
  final PhoneTransferSender sender;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenHome;
  final Future<void> Function(PhoneTransferFile file)? onOpenFile;
  final Future<void> Function(PhoneTransferFile file)? onShareFile;
  final Future<void> Function(PhoneTransferFile file)? onSendAgain;
  final bool Function(PhoneTransferFile file)? canUseFileAction;

  /// Opens the laptop's shared folders to pull files from (ADR 0026).
  final VoidCallback? onBrowseLaptop;

  @override
  State<TransferFilesScreen> createState() => _TransferFilesScreenState();
}

class _TransferFilesScreenState extends State<TransferFilesScreen> {
  final _search = TextEditingController();
  bool _searching = false;
  String _query = '';
  final _byId = <String, PhoneTransferBatch>{};

  // A load and the sender's own updates can cross. These say which batches
  // changed after a load began, so it does not put the old state back.
  final _changedAt = <String, int>{};
  var _changes = 0;
  var _loadGeneration = 0;
  PhoneTransferDirection? _direction;
  _FilesFilter _filter = _FilesFilter.all;
  _DateFilter _dateFilter = _DateFilter.all;
  final _selectedTransferIds = <String>{};
  bool _loading = true;
  bool _sending = false;

  /// Bytes arrive many times a second, so only the live card listens to this.
  /// The screen rebuilds when the card comes, goes or changes transfer.
  final _liveProgress = ValueNotifier<PhoneTransferProgress?>(null);
  StreamSubscription<PhoneTransferProgress>? _progressSubscription;
  StreamSubscription<PhoneTransferBatch>? _batchSubscription;
  StreamSubscription<PhoneTransferBatch>? _snapshotSubscription;

  @override
  void initState() {
    super.initState();
    _search.addListener(_refreshView);
    _progressSubscription = widget.sender.progress.listen(_onProgress);
    _batchSubscription = widget.sender.batchesCreated.listen(_onBatch);
    _snapshotSubscription = widget.sender.snapshots.listen((batch) {
      if (_liveProgress.value?.transferId == batch.transferId &&
          _canRemoveFromHistory(batch)) {
        _showLive(null);
      }
      _onBatch(batch);
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _search
      ..removeListener(_refreshView)
      ..dispose();
    unawaited(_progressSubscription?.cancel());
    unawaited(_batchSubscription?.cancel());
    unawaited(_snapshotSubscription?.cancel());
    _liveProgress.dispose();
    super.dispose();
  }

  Iterable<PhoneTransferBatch> get _batches => _byId.values;

  /// The controller also speaks up when only the cursor moves.
  void _refreshView() {
    final query = _search.text;
    if (query != _query) setState(() => _query = query);
  }

  void _onProgress(PhoneTransferProgress progress) {
    final finished = _byId[progress.transferId];
    final historyPublished =
        _isTerminalProgress(progress) &&
        finished != null &&
        _canRemoveFromHistory(finished);
    _showLive(historyPublished ? null : progress);
  }

  void _showLive(PhoneTransferProgress? next) {
    if (!mounted) return;
    final current = _liveProgress.value;
    final sameCard =
        (current == null) == (next == null) &&
        current?.transferId == next?.transferId;
    if (sameCard) {
      _liveProgress.value = next;
    } else {
      setState(() => _liveProgress.value = next);
    }
  }

  void _onBatch(PhoneTransferBatch batch) {
    if (!mounted) return;
    _changedAt[batch.transferId] = ++_changes;
    final shown = _byId[batch.transferId];
    if (shown != null && _sameRow(shown, batch)) {
      _byId[batch.transferId] = batch;
    } else {
      setState(() => _byId[batch.transferId] = batch);
    }
  }

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    final since = _changes;
    final loaded = {
      for (final batch in await widget.history.load()) batch.transferId: batch,
    };
    if (!mounted || generation != _loadGeneration) return;
    for (final MapEntry(key: id, value: batch) in _byId.entries) {
      if ((_changedAt[id] ?? 0) > since &&
          batch.updatedAtMs >= (loaded[id]?.updatedAtMs ?? 0)) {
        loaded[id] = batch;
      }
    }
    setState(() {
      _byId
        ..clear()
        ..addAll(loaded);
      _loading = false;
    });
  }

  Future<void> _chooseFiles() async {
    if (_sending) return;
    final List<VidyutPickedFile> selected;
    try {
      selected = await const VidyutFiles().pickFiles();
    } on Object catch (error) {
      sharedDebugLog.add('files', 'Selection failed: $error', isError: true);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Couldn't select files. Try again.")),
        );
      }
      return;
    }
    if (!mounted || selected.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await widget.sender.enqueueAll(
        selected
            .map(
              (file) => PhoneTransferSource(
                path: file.path,
                uri: file.uri,
                filename: file.filename,
                mime: file.mime,
                size: file.size,
                lastModifiedMs: file.lastModifiedMs,
                persisted: file.persisted,
                grantAlreadyRetained: file.persisted,
              ),
            )
            .toList(),
      );
    } on Object catch (error) {
      sharedDebugLog.add('files', 'Transfer failed: $error', isError: true);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Couldn't start the transfer. Try again."),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          _liveProgress.value = null;
        });
      }
      await _load();
    }
  }

  Future<void> _retry(PhoneTransferBatch batch) async {
    if (_sending) return;
    setState(() => _sending = true);
    try {
      // The row can be older than the batch when only byte counts moved.
      await widget.sender.retry(_byId[batch.transferId] ?? batch);
    } on Object catch (error) {
      sharedDebugLog.add('files', 'Retry failed: $error', isError: true);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Couldn't retry the transfer. Try again."),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          _liveProgress.value = null;
        });
      }
    }
    await _load();
  }

  Future<void> _remove(PhoneTransferBatch batch) async {
    await widget.sender.removeHistory(batch);
    await _load();
  }

  Future<void> _clear() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear transfer history?'),
        content: const Text(
          'This removes transfer records only. Sent and received files remain untouched.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Clear history'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.sender.clearHistory();
    await _load();
  }

  bool _liveIsVisible(String? transferId, _RowFilter shows) {
    final batch = _byId[transferId];
    return batch == null || shows(batch);
  }

  /// What the search, chips and filter sheet let through. The parts that are
  /// the same for every batch are worked out once, here.
  _RowFilter _rowFilter() {
    final query = _query.trim().toLowerCase();
    final now = DateTime.now();
    return (batch) {
      if (_direction != null && batch.direction != _direction) return false;
      if (!_matchesDateFilter(batch, now)) return false;
      switch (_filter) {
        case _FilesFilter.all:
          break;
        case _FilesFilter.active:
          if (!_isActiveBatch(batch)) return false;
        case _FilesFilter.needsAttention:
          if (!_needsAttention(batch)) return false;
      }
      return query.isEmpty ||
          batch.files.any(
            (file) => file.filename.toLowerCase().contains(query),
          );
    };
  }

  @override
  Widget build(BuildContext context) {
    final shows = _rowFilter();
    final live = _liveProgress.value;
    final visible = _batches.where(shows).toList()
      ..sort((left, right) => right.createdAtMs.compareTo(left.createdAtMs));
    final active = visible
        .where(
          (batch) =>
              _isActiveBatch(batch) && batch.transferId != live?.transferId,
        )
        .toList();
    final history = visible.where((batch) => !_isActiveBatch(batch)).toList();
    final groupedHistory = _groupByDate(history);
    final showEmpty = !_loading && _batches.isEmpty;
    final showNoResults = !_loading && _batches.isNotEmpty && visible.isEmpty;
    final selectionMode = _selectedTransferIds.isNotEmpty;
    final content = _loading
        ? const Center(child: CircularProgressIndicator())
        : CustomScrollView(
            slivers: [
              if (widget.onBrowseLaptop != null && !_searching)
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  sliver: SliverToBoxAdapter(
                    child: _BrowseLaptopTile(onTap: widget.onBrowseLaptop!),
                  ),
                ),
              if (_showFilterChips)
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  sliver: SliverToBoxAdapter(child: _buildFilters()),
                ),
              if (showEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: _EmptyFiles(onSend: _chooseFiles),
                )
              else if (showNoResults)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: _NoResults(onClear: _clearFilters),
                )
              else ...[
                if (live != null && _liveIsVisible(live.transferId, shows))
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
                    sliver: SliverToBoxAdapter(
                      child: RepaintBoundary(
                        child: ValueListenableBuilder(
                          valueListenable: _liveProgress,
                          builder: (context, progress, _) => progress == null
                              ? const SizedBox.shrink()
                              : _LiveTransferCard(
                                  progress: progress,
                                  onCancel: _canCancelLive(progress)
                                      ? () => widget.sender.cancelBatch(
                                          progress.transferId!,
                                        )
                                      : null,
                                ),
                        ),
                      ),
                    ),
                  ),
                if (active.isNotEmpty) ...[
                  _sectionHeader('Active'),
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
                    sliver: SliverList.separated(
                      itemCount: active.length,
                      separatorBuilder: (_, _) => const _RowDivider(),
                      itemBuilder: (_, index) => _TransferRow(
                        batch: active[index],
                        onRetry: null,
                        onCancel: _cancelCallback(active[index]),
                        onRemove: () => _remove(active[index]),
                        onTap: () => _showBatchDetails(active[index]),
                      ),
                    ),
                  ),
                ],
                for (final entry in groupedHistory.entries) ...[
                  _sectionHeader(entry.key),
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
                    sliver: SliverList.separated(
                      itemCount: entry.value.length,
                      separatorBuilder: (_, _) => const _RowDivider(),
                      itemBuilder: (_, index) {
                        final batch = entry.value[index];
                        final canSelect = _canRemoveFromHistory(batch);
                        return _TransferRow(
                          batch: batch,
                          onRetry: _retryCallback(batch),
                          onCancel: _cancelCallback(batch),
                          onRemove: () => _remove(batch),
                          onOpenSettings: widget.onOpenSettings,
                          onTap: selectionMode && canSelect
                              ? () => _toggleSelection(batch)
                              : () => _openOrShowDetails(batch),
                          offersDetails: () => _openable(batch) != null,
                          onDetails: () => _showBatchDetails(batch),
                          onLongPress: canSelect
                              ? () => _toggleSelection(batch)
                              : null,
                          selected: _selectedTransferIds.contains(
                            batch.transferId,
                          ),
                          selectionMode: selectionMode,
                        );
                      },
                    ),
                  ),
                ],
                const SliverPadding(padding: EdgeInsets.only(bottom: 112)),
              ],
            ],
          );
    return PopScope(
      canPop: !_searching,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closeSearch();
      },
      child: Scaffold(
        appBar: _buildAppBar(selectionMode),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: selectionMode || _sending ? null : _chooseFiles,
          icon: const Icon(Icons.add, size: 28),
          label: const Text('Send files'),
        ),
        bottomNavigationBar: selectionMode ? _buildSelectionBar() : null,
        body: LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth < 600) return content;
            return Row(
              children: [
                NavigationRail(
                  selectedIndex: 1,
                  onDestinationSelected: (index) {
                    if (index == 0) widget.onOpenHome?.call();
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
                Expanded(
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 800),
                      child: content,
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  bool get _showFilterChips {
    if (_filter != _FilesFilter.all) return true;
    return _batches.any(_isActiveBatch) || _batches.any(_needsAttention);
  }

  void _openSearch() => setState(() => _searching = true);

  void _closeSearch() {
    _search.clear();
    setState(() => _searching = false);
  }

  Widget _buildFilters() {
    final scheme = Theme.of(context).colorScheme;
    final active = _batches.where(_isActiveBatch).length;
    final attention = _batches.where(_needsAttention).length;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          _FilterButton(
            label: 'All · ${_batches.length}',
            selected: _filter == _FilesFilter.all,
            onTap: () => setState(() => _filter = _FilesFilter.all),
          ),
          if (active > 0 || _filter == _FilesFilter.active) ...[
            const SizedBox(width: 8),
            _FilterButton(
              label: 'Active · $active',
              selected: _filter == _FilesFilter.active,
              dotColor: VidyutStatusColors.of(context).active,
              onTap: () => setState(() => _filter = _FilesFilter.active),
            ),
          ],
          if (attention > 0 || _filter == _FilesFilter.needsAttention) ...[
            const SizedBox(width: 8),
            _FilterButton(
              label: 'Needs attention · $attention',
              selected: _filter == _FilesFilter.needsAttention,
              dotColor: scheme.error,
              onTap: () =>
                  setState(() => _filter = _FilesFilter.needsAttention),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _showDirectionFilter() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) {
        final scheme = Theme.of(context).colorScheme;
        return SafeArea(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Filter transfers',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 8),
                  ListTile(
                    leading: Icon(
                      _direction == null
                          ? Icons.radio_button_checked
                          : Icons.radio_button_unchecked,
                      color: _direction == null
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                    ),
                    title: const Text('All directions'),
                    onTap: () {
                      setState(() => _direction = null);
                      Navigator.pop(context);
                    },
                  ),
                  ListTile(
                    leading: Icon(
                      _direction == PhoneTransferDirection.sent
                          ? Icons.radio_button_checked
                          : Icons.radio_button_unchecked,
                      color: _direction == PhoneTransferDirection.sent
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                    ),
                    title: const Text('Sent'),
                    onTap: () {
                      setState(() => _direction = PhoneTransferDirection.sent);
                      Navigator.pop(context);
                    },
                  ),
                  ListTile(
                    leading: Icon(
                      _direction == PhoneTransferDirection.received
                          ? Icons.radio_button_checked
                          : Icons.radio_button_unchecked,
                      color: _direction == PhoneTransferDirection.received
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                    ),
                    title: const Text('Received'),
                    onTap: () {
                      setState(
                        () => _direction = PhoneTransferDirection.received,
                      );
                      Navigator.pop(context);
                    },
                  ),
                  const Divider(height: 24),
                  Text(
                    'Date',
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  _DateFilterTile(
                    label: 'All dates',
                    selected: _dateFilter == _DateFilter.all,
                    onTap: () {
                      setState(() => _dateFilter = _DateFilter.all);
                      Navigator.pop(context);
                    },
                  ),
                  _DateFilterTile(
                    label: 'Today',
                    selected: _dateFilter == _DateFilter.today,
                    onTap: () {
                      setState(() => _dateFilter = _DateFilter.today);
                      Navigator.pop(context);
                    },
                  ),
                  _DateFilterTile(
                    label: 'Yesterday',
                    selected: _dateFilter == _DateFilter.yesterday,
                    onTap: () {
                      setState(() => _dateFilter = _DateFilter.yesterday);
                      Navigator.pop(context);
                    },
                  ),
                  _DateFilterTile(
                    label: 'Earlier',
                    selected: _dateFilter == _DateFilter.earlier,
                    onTap: () {
                      setState(() => _dateFilter = _DateFilter.earlier);
                      Navigator.pop(context);
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  void _clearFilters() {
    _search.clear();
    setState(() {
      _filter = _FilesFilter.all;
      _direction = null;
      _dateFilter = _DateFilter.all;
    });
  }

  bool _matchesDateFilter(PhoneTransferBatch batch, DateTime now) {
    if (_dateFilter == _DateFilter.all) return true;
    final date = DateTime.fromMillisecondsSinceEpoch(
      batch.createdAtMs,
    ).toLocal();
    final days = _calendarDayDifference(now, date);
    return switch (_dateFilter) {
      _DateFilter.all => true,
      _DateFilter.today => days == 0,
      _DateFilter.yesterday => days == 1,
      _DateFilter.earlier => days > 1,
    };
  }

  PreferredSizeWidget _buildAppBar(bool selectionMode) {
    if (selectionMode) {
      return AppBar(
        leading: IconButton(
          tooltip: 'Cancel selection',
          onPressed: _clearSelection,
          icon: const Icon(Icons.close),
        ),
        title: Text('${_selectedTransferIds.length} selected'),
        actions: [
          IconButton(
            tooltip: 'Remove selected from history',
            onPressed: _removeSelected,
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      );
    }
    if (_searching) {
      return AppBar(
        leading: IconButton(
          tooltip: 'Close search',
          onPressed: _closeSearch,
          icon: const Icon(Icons.arrow_back),
        ),
        title: TextField(
          controller: _search,
          autofocus: true,
          textInputAction: TextInputAction.search,
          decoration: const InputDecoration(
            hintText: 'Search filenames',
            border: InputBorder.none,
          ),
        ),
        actions: [
          if (_search.text.isNotEmpty)
            IconButton(
              tooltip: 'Clear search',
              onPressed: _search.clear,
              icon: const Icon(Icons.close),
            ),
          _filterIconButton(),
        ],
      );
    }
    return AppBar(
      title: const Text('Files'),
      actions: [
        if (_batches.isNotEmpty)
          IconButton(
            tooltip: 'Search filenames',
            onPressed: _openSearch,
            icon: const Icon(Icons.search),
          ),
        if (_batches.isNotEmpty) _filterIconButton(),
        if (_batches.isNotEmpty)
          PopupMenuButton<String>(
            tooltip: 'More',
            onSelected: (value) {
              if (value == 'clear') unawaited(_clear());
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'clear', child: Text('Clear history')),
            ],
          ),
      ],
    );
  }

  Widget _filterIconButton() {
    final narrowed = _direction != null || _dateFilter != _DateFilter.all;
    return IconButton(
      tooltip: 'Filter by direction or date',
      onPressed: _showDirectionFilter,
      isSelected: narrowed,
      icon: Badge(
        isLabelVisible: narrowed,
        smallSize: 8,
        child: const Icon(Icons.tune_outlined),
      ),
    );
  }

  Widget _buildSelectionBar() => SafeArea(
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: FilledButton.icon(
        onPressed: _removeSelected,
        icon: const Icon(Icons.delete_outline),
        label: Text('Remove from history (${_selectedTransferIds.length})'),
      ),
    ),
  );

  void _toggleSelection(PhoneTransferBatch batch) {
    setState(() {
      if (!_selectedTransferIds.add(batch.transferId)) {
        _selectedTransferIds.remove(batch.transferId);
      }
    });
  }

  void _clearSelection() => setState(_selectedTransferIds.clear);

  Future<void> _removeSelected() async {
    if (_selectedTransferIds.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          'Remove ${_selectedTransferIds.length} '
          '${_selectedTransferIds.length == 1 ? 'transfer' : 'transfers'}?',
        ),
        content: const Text(
          'This removes history only. Files on your devices are not deleted.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final selected = _selectedTransferIds.toSet();
    for (final batch
        in _batches
            .where((item) => selected.contains(item.transferId))
            .toList()) {
      await widget.sender.removeHistory(batch);
    }
    _selectedTransferIds.clear();
    await _load();
  }

  /// The one finished file a tap on [batch] opens. Anything else (several
  /// files, a failure, a file that is gone) shows the details instead.
  PhoneTransferFile? _openable(PhoneTransferBatch batch) {
    if (widget.onOpenFile == null || batch.files.length != 1) return null;
    final file = batch.files.single;
    if (file.status != PhoneTransferStatus.completed) return null;
    if (!(widget.canUseFileAction?.call(file) ?? true)) return null;
    return file;
  }

  /// Whether the file is still there is found out by opening it, which is too
  /// slow to do for every row on every frame of a scroll, so a tap asks.
  void _openOrShowDetails(PhoneTransferBatch batch) {
    final openable = _openable(batch);
    unawaited(openable == null ? _showBatchDetails(batch) : _open(openable));
  }

  Future<void> _open(PhoneTransferFile file) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await widget.onOpenFile!(file);
    } on Object catch (_) {
      messenger.showSnackBar(
        const SnackBar(content: Text("Couldn't open that file.")),
      );
    }
  }

  Future<void> _showBatchDetails(PhoneTransferBatch batch) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => _BatchDetailsSheet(
        batch: batch,
        onOpenFile: widget.onOpenFile,
        onShareFile: widget.onShareFile,
        onSendAgain: widget.onSendAgain,
        canSendAgain: widget.sender.canSendAgain,
        canUseFileAction: widget.canUseFileAction,
        onRetry: _retryCallback(batch),
        onRemove: () async {
          Navigator.pop(context);
          await _remove(batch);
        },
        onOpenSettings: widget.onOpenSettings,
      ),
    );
  }

  VoidCallback? _retryCallback(PhoneTransferBatch batch) {
    final retryable =
        batch.status == PhoneTransferStatus.failed ||
        batch.status == PhoneTransferStatus.completedWithIssues ||
        batch.status == PhoneTransferStatus.cancelled ||
        batch.status == PhoneTransferStatus.waitingForSource;
    return retryable ? () => _retry(batch) : null;
  }

  VoidCallback? _cancelCallback(PhoneTransferBatch batch) {
    return _canCancelBatch(batch)
        ? () => widget.sender.cancelBatch(batch.transferId)
        : null;
  }

  SliverToBoxAdapter _sectionHeader(String title) => SliverToBoxAdapter(
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
      child: Text(title, style: Theme.of(context).textTheme.titleMedium),
    ),
  );
}
