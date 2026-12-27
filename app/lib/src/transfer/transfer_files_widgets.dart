part of 'transfer_files_screen.dart';

enum _FilesFilter { all, active, needsAttention }

enum _DateFilter { all, today, yesterday, earlier }

bool _isActiveBatch(PhoneTransferBatch batch) => switch (batch.status) {
  PhoneTransferStatus.preparing ||
  PhoneTransferStatus.queued ||
  PhoneTransferStatus.active ||
  PhoneTransferStatus.paused => true,
  _ => false,
};

bool _canCancelBatch(PhoneTransferBatch batch) => switch (batch.status) {
  PhoneTransferStatus.completed ||
  PhoneTransferStatus.completedWithIssues ||
  PhoneTransferStatus.failed ||
  PhoneTransferStatus.cancelled ||
  PhoneTransferStatus.expired => false,
  _ => true,
};

bool _canRemoveFromHistory(PhoneTransferBatch batch) => switch (batch.status) {
  PhoneTransferStatus.completed ||
  PhoneTransferStatus.completedWithIssues ||
  PhoneTransferStatus.failed ||
  PhoneTransferStatus.cancelled ||
  PhoneTransferStatus.expired => true,
  _ => false,
};

bool _canCancelLive(PhoneTransferProgress progress) {
  if (progress.transferId == null) return false;
  return switch (progress.stage) {
    PhoneTransferProgressStage.completed ||
    PhoneTransferProgressStage.failed => false,
    _ => true,
  };
}

bool _isTerminalProgress(PhoneTransferProgress progress) =>
    progress.stage == PhoneTransferProgressStage.completed ||
    progress.stage == PhoneTransferProgressStage.failed;

bool _needsAttention(PhoneTransferBatch batch) => switch (batch.status) {
  PhoneTransferStatus.failed ||
  PhoneTransferStatus.completedWithIssues ||
  PhoneTransferStatus.waitingForSource ||
  PhoneTransferStatus.expired => true,
  _ => false,
};

Map<String, List<PhoneTransferBatch>> _groupByDate(
  Iterable<PhoneTransferBatch> batches,
) {
  final now = DateTime.now();
  final grouped = <String, List<PhoneTransferBatch>>{};
  for (final batch in batches) {
    grouped
        .putIfAbsent(_dateGroup(batch.createdAtMs, now), () => [])
        .add(batch);
  }
  return grouped;
}

/// Whether [a] and [b] look the same in the list. Byte counts move with every
/// few megabytes sent and belong to the live card alone.
bool _sameRow(PhoneTransferBatch a, PhoneTransferBatch b) {
  if (a.status != b.status ||
      a.direction != b.direction ||
      a.createdAtMs != b.createdAtMs ||
      a.files.length != b.files.length) {
    return false;
  }
  for (final (index, before) in a.files.indexed) {
    final after = b.files[index];
    if (before.status != after.status ||
        before.filename != after.filename ||
        before.size != after.size ||
        before.errorCode != after.errorCode ||
        before.errorDetail != after.errorDetail ||
        before.destinationPath != after.destinationPath ||
        before.sourceReference?.reference != after.sourceReference?.reference) {
      return false;
    }
  }
  return true;
}

String _dateGroup(int timestampMs, DateTime now) {
  final date = DateTime.fromMillisecondsSinceEpoch(timestampMs).toLocal();
  final days = _calendarDayDifference(now, date);
  if (days == 0) return 'Today';
  if (days == 1) return 'Yesterday';
  if (days > 1 && days < 7) return 'Earlier this week';
  return 'Earlier';
}

int _calendarDayDifference(DateTime now, DateTime candidate) {
  final today = DateTime.utc(now.year, now.month, now.day);
  final date = DateTime.utc(candidate.year, candidate.month, candidate.day);
  return today.difference(date).inDays;
}

String _timeLabel(BuildContext context, int timestampMs) {
  final date = DateTime.fromMillisecondsSinceEpoch(timestampMs).toLocal();
  return MaterialLocalizations.of(context).formatTimeOfDay(
    TimeOfDay.fromDateTime(date),
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
}

class _FilterButton extends StatelessWidget {
  const _FilterButton({
    required this.label,
    required this.selected,
    required this.onTap,
    this.dotColor,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color? dotColor;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return OutlinedButton(
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 40),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        backgroundColor: selected ? scheme.primaryContainer : null,
        foregroundColor: selected
            ? scheme.onPrimaryContainer
            : scheme.onSurface,
        side: BorderSide(
          color: selected ? scheme.primary : scheme.outlineVariant,
          width: selected ? 1.5 : 1,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label),
          if (dotColor != null) ...[
            const SizedBox(width: 8),
            Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: dotColor,
                shape: BoxShape.circle,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _DateFilterTile extends StatelessWidget {
  const _DateFilterTile({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      leading: Icon(
        selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
        color: selected ? scheme.primary : scheme.onSurfaceVariant,
      ),
      title: Text(label),
      onTap: onTap,
    );
  }
}

class _TransferRow extends StatelessWidget {
  const _TransferRow({
    required this.batch,
    required this.onRemove,
    required this.onTap,
    this.onRetry,
    this.onCancel,
    this.onOpenSettings,
    this.offersDetails,
    this.onDetails,
    this.onLongPress,
    this.selected = false,
    this.selectionMode = false,
  });

  final PhoneTransferBatch batch;
  final VoidCallback onRemove;
  final VoidCallback onTap;

  /// Whether a tap does something other than show the details, so the menu
  /// keeps a way to them. Asked when the menu opens, since the answer can take
  /// a look at the file itself.
  final bool Function()? offersDetails;
  final VoidCallback? onDetails;
  final VoidCallback? onRetry;
  final VoidCallback? onCancel;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onLongPress;
  final bool selected;
  final bool selectionMode;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final first = batch.files.isEmpty ? null : batch.files.first;
    final title = batch.files.length == 1
        ? first!.filename
        : '${batch.files.length} files';
    final size = batch.files.fold<int>(0, (sum, file) => sum + file.size);
    final status = _statusVisual(context, batch.status);
    final subtitle =
        '${_directionLabel(batch.direction)} · ${_bytes(size)} · '
        '${_timeLabel(context, batch.createdAtMs)}';
    final sent = batch.direction == PhoneTransferDirection.sent;
    final failure = batch.files
        .where((file) => file.status == PhoneTransferStatus.failed)
        .firstOrNull;
    final radius = BorderRadius.circular(16);
    // Plain rows; only a selected or failing one gets a tinted background.
    final tinted = selected || _needsAttention(batch);
    return Material(
      color: selected
          ? scheme.secondaryContainer
          : tinted
          ? status.background
          : Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: radius),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        customBorder: RoundedRectangleBorder(borderRadius: radius),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 12, 8, 12),
          child: Row(
            children: [
              if (selectionMode)
                Checkbox(
                  value: selected,
                  onChanged: (_) => onTap(),
                  activeColor: scheme.primary,
                )
              else
                _BatchLeading(batch: batch),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    MiddleEllipsisText(
                      title,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Icon(
                          sent
                              ? Icons.arrow_upward_rounded
                              : Icons.arrow_downward_rounded,
                          size: 14,
                          color: scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ),
                      ],
                    ),
                    if (failure != null) ...[
                      const SizedBox(height: 5),
                      Text(
                        _failureReason(failure),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(
                          context,
                        ).textTheme.bodySmall?.copyWith(color: scheme.error),
                      ),
                    ],
                  ],
                ),
              ),
              // A finished transfer needs no badge; only the others say why.
              if (batch.status != PhoneTransferStatus.completed) ...[
                const SizedBox(width: 8),
                Icon(
                  status.icon,
                  color: status.color,
                  size: 22,
                  semanticLabel: _statusLabel(batch.status),
                ),
              ],
              if (!selectionMode)
                PopupMenuButton<String>(
                  tooltip: 'Transfer actions',
                  onSelected: (value) {
                    if (value == 'details') onDetails?.call();
                    if (value == 'retry') onRetry?.call();
                    if (value == 'cancel') onCancel?.call();
                    if (value == 'remove') onRemove();
                    if (value == 'settings') onOpenSettings?.call();
                  },
                  itemBuilder: (_) => [
                    if (offersDetails?.call() ?? false)
                      const PopupMenuItem(
                        value: 'details',
                        child: Text('Details'),
                      ),
                    if (onRetry != null)
                      const PopupMenuItem(value: 'retry', child: Text('Retry')),
                    if (onCancel != null)
                      const PopupMenuItem(
                        value: 'cancel',
                        child: Text('Cancel transfer'),
                      ),
                    if (failure?.errorCode == 'file_too_large' &&
                        onOpenSettings != null)
                      const PopupMenuItem(
                        value: 'settings',
                        child: Text('Open transfer settings'),
                      ),
                    if (_canRemoveFromHistory(batch))
                      const PopupMenuItem(
                        value: 'remove',
                        child: Text('Remove from history'),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RowDivider extends StatelessWidget {
  const _RowDivider();

  @override
  Widget build(BuildContext context) =>
      const Divider(height: 1, indent: 68, endIndent: 8);
}

/// The way into the laptop's folders, kept as a plain labelled row so it
/// reads as a place to go rather than a filter.
class _BrowseLaptopTile extends StatelessWidget {
  const _BrowseLaptopTile({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Icon(Icons.laptop_outlined, color: scheme.onSurfaceVariant),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  "Browse your laptop's folders",
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              Icon(Icons.chevron_right, color: scheme.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }
}

class _BatchDetailsSheet extends StatelessWidget {
  const _BatchDetailsSheet({
    required this.batch,
    required this.onRemove,
    this.onOpenFile,
    this.onShareFile,
    this.onSendAgain,
    this.canSendAgain,
    this.canUseFileAction,
    this.onRetry,
    this.onOpenSettings,
  });

  final PhoneTransferBatch batch;
  final VoidCallback onRemove;
  final Future<void> Function(PhoneTransferFile file)? onOpenFile;
  final Future<void> Function(PhoneTransferFile file)? onShareFile;
  final Future<void> Function(PhoneTransferFile file)? onSendAgain;
  final bool Function(PhoneTransferFile file)? canSendAgain;
  final bool Function(PhoneTransferFile file)? canUseFileAction;
  final VoidCallback? onRetry;
  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final firstFile = batch.files.isEmpty ? null : batch.files.first;
    final size = batch.files.fold<int>(0, (sum, item) => sum + item.size);
    final status = _statusVisual(context, batch.status);
    final completed = batch.files
        .where((file) => file.status == PhoneTransferStatus.completed)
        .toList();
    // A pull can hold a thousand files, so past a couple of screens' worth
    // their actions are built, and the files looked at, as they scroll into
    // view.
    final lazy = completed.length > 20;
    return SafeArea(
      child: CustomScrollView(
        shrinkWrap: true,
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _BatchLeading(batch: batch),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              batch.files.length == 1
                                  ? firstFile!.filename
                                  : '${batch.files.length} files',
                              style: Theme.of(context).textTheme.headlineMedium,
                            ),
                            const SizedBox(height: 8),
                            _StatusBadge(
                              label: _statusLabel(batch.status),
                              color: status.color,
                              background: status.background,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              '${_bytes(size)} · ${_directionLabel(batch.direction)} · ${_dateGroup(batch.createdAtMs, DateTime.now())}, ${_timeLabel(context, batch.createdAtMs)}',
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: ListTile(
                      leading: CircleAvatar(
                        backgroundColor: scheme.primaryContainer,
                        foregroundColor: scheme.onPrimaryContainer,
                        child: const Icon(Icons.laptop_mac_outlined),
                      ),
                      title: Text(_savedLocationLabel(batch)),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            sliver: lazy
                ? SliverList.builder(
                    itemCount: completed.length,
                    itemBuilder: (context, index) =>
                        _fileActions(context, completed[index]),
                  )
                : SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final file in completed)
                          _fileActions(context, file),
                      ],
                    ),
                  ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (onRetry != null)
                    _DetailAction(
                      icon: Icons.refresh,
                      label: 'Retry',
                      onTap: () {
                        Navigator.pop(context);
                        onRetry!();
                      },
                      color: scheme.primary,
                    ),
                  if (batch.files.any(
                        (item) => item.errorCode == 'file_too_large',
                      ) &&
                      onOpenSettings != null)
                    _DetailAction(
                      icon: Icons.settings_outlined,
                      label: 'Open transfer settings',
                      onTap: () {
                        Navigator.pop(context);
                        onOpenSettings!();
                      },
                    ),
                  if (_canRemoveFromHistory(batch)) ...[
                    const Divider(height: 24),
                    _DetailAction(
                      icon: Icons.delete_outline,
                      label: 'Remove from history',
                      color: scheme.error,
                      onTap: onRemove,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Removing history does not delete the file.',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _fileActions(BuildContext context, PhoneTransferFile file) {
    final usable =
        (onOpenFile != null || onShareFile != null) &&
        (canUseFileAction?.call(file) ?? true);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (batch.files.length > 1)
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 4),
            child: Text(
              file.filename,
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
        if (onOpenFile != null && usable)
          _DetailAction(
            icon: Icons.open_in_new,
            label: 'Open',
            onTap: () =>
                unawaited(_runAction(context, 'Open', onOpenFile, file)),
          ),
        if (onShareFile != null && usable)
          _DetailAction(
            icon: Icons.share_outlined,
            label: 'Share',
            onTap: () =>
                unawaited(_runAction(context, 'Share', onShareFile, file)),
          ),
        if (onSendAgain != null && canSendAgain?.call(file) == true)
          _DetailAction(
            icon: Icons.send_outlined,
            label: 'Send again',
            onTap: () =>
                unawaited(_runAction(context, 'Send again', onSendAgain, file)),
          ),
      ],
    );
  }

  Future<void> _runAction(
    BuildContext context,
    String label,
    Future<void> Function(PhoneTransferFile file)? action,
    PhoneTransferFile file,
  ) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    Navigator.pop(context);
    if (action == null) return;
    try {
      await action(file);
    } catch (_) {
      messenger?.showSnackBar(SnackBar(content: Text('$label failed.')));
    }
  }
}

class _DetailAction extends StatelessWidget {
  const _DetailAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.color,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final foreground = color ?? scheme.onSurface;
    return ListTile(
      leading: Icon(icon, color: foreground),
      title: Text(
        label,
        style: Theme.of(context).textTheme.bodyLarge?.copyWith(color: color),
      ),
      onTap: onTap,
    );
  }
}

/// The picture on a transfer row: a thumbnail of a finished photo, else the
/// icon for what the file is.
class _BatchLeading extends StatelessWidget {
  const _BatchLeading({required this.batch});

  final PhoneTransferBatch batch;

  @override
  Widget build(BuildContext context) {
    final files = batch.files;
    if (files.isEmpty) return const _FileTypeIcon(kind: FileKind.other);
    final kinds = files.map((file) => fileKindOf(file.filename)).toSet();
    if (files.length > 1 && kinds.length > 1) {
      return const _FileTypeIcon(kind: null);
    }
    final kind = kinds.first;
    final first = files.first;
    final single =
        files.length == 1 &&
        first.status == PhoneTransferStatus.completed &&
        kind == FileKind.image;
    final path = single ? _thumbnailPath(first) : null;
    return _FileTypeIcon(
      kind: kind,
      imagePath: path,
      // A picture sent from the phone is only a content URI, not a path.
      imageUri: single && path == null ? _thumbnailUri(first) : null,
      imageSize: first.size,
    );
  }

  String? _thumbnailUri(PhoneTransferFile file) {
    final uri = transferFileActionTarget(file)['uri'];
    return uri is String && uri.isNotEmpty ? uri : null;
  }

  /// A readable file path for [file], or null when it is only a content URI.
  String? _thumbnailPath(PhoneTransferFile file) {
    final path = transferFileActionTarget(file)['path'];
    return path is String && path.isNotEmpty ? path : null;
  }
}

class _FileTypeIcon extends StatelessWidget {
  const _FileTypeIcon({
    required this.kind,
    this.imagePath,
    this.imageUri,
    this.imageSize = 0,
  });

  /// Null stands for a mixed batch.
  final FileKind? kind;
  final String? imagePath;
  final String? imageUri;
  final int imageSize;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final icon = Icon(
      kind?.icon ?? Icons.folder_copy_outlined,
      color: scheme.primary,
      size: 28,
    );
    final path = imagePath;
    final uri = imageUri;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: SizedBox(
        width: 48,
        height: 48,
        child: path == null && uri != null && imageSize <= sourceThumbnailLimit
            ? ClipRRect(
                borderRadius: BorderRadius.circular(11),
                child: SourceThumbnail(
                  key: ValueKey(uri),
                  uri: uri,
                  size: imageSize,
                  fallback: icon,
                ),
              )
            : path == null
            ? icon
            : ClipRRect(
                borderRadius: BorderRadius.circular(11),
                child: Image.file(
                  File(path),
                  fit: BoxFit.cover,
                  cacheWidth: 144,
                  gaplessPlayback: true,
                  excludeFromSemantics: true,
                  errorBuilder: (_, _, _) => icon,
                ),
              ),
      ),
    );
  }
}

class _StatusVisual {
  const _StatusVisual(this.icon, this.color, this.background);

  final IconData icon;
  final Color color;
  final Color background;
}

_StatusVisual _statusVisual(BuildContext context, PhoneTransferStatus status) {
  final scheme = Theme.of(context).colorScheme;
  final statusColors = VidyutStatusColors.of(context);
  return switch (status) {
    PhoneTransferStatus.completed => _StatusVisual(
      Icons.check_circle_outline,
      statusColors.success,
      statusColors.successContainer,
    ),
    PhoneTransferStatus.completedWithIssues => _StatusVisual(
      Icons.warning_amber_outlined,
      statusColors.warning,
      statusColors.warningContainer,
    ),
    PhoneTransferStatus.failed || PhoneTransferStatus.expired => _StatusVisual(
      Icons.error_outline,
      scheme.error,
      scheme.errorContainer,
    ),
    PhoneTransferStatus.waitingForSource => _StatusVisual(
      Icons.error_outline,
      statusColors.warning,
      statusColors.warningContainer,
    ),
    PhoneTransferStatus.cancelled => _StatusVisual(
      Icons.cancel_outlined,
      scheme.onSurfaceVariant,
      scheme.secondaryContainer,
    ),
    _ => _StatusVisual(
      Icons.timelapse_outlined,
      statusColors.active,
      statusColors.activeContainer,
    ),
  };
}

String _statusLabel(PhoneTransferStatus status) => switch (status) {
  PhoneTransferStatus.preparing => 'Preparing',
  PhoneTransferStatus.waitingForSource => 'Waiting for source',
  PhoneTransferStatus.queued => 'Queued',
  PhoneTransferStatus.active => 'Transferring',
  PhoneTransferStatus.paused => 'Paused',
  PhoneTransferStatus.completed => 'Completed',
  PhoneTransferStatus.completedWithIssues => 'Completed with issues',
  PhoneTransferStatus.failed => 'Failed',
  PhoneTransferStatus.cancelled => 'Cancelled',
  PhoneTransferStatus.expired => 'Expired',
};

String _directionLabel(PhoneTransferDirection direction) =>
    direction == PhoneTransferDirection.sent
    ? 'Sent to your laptop'
    : 'Received from your laptop';

String _savedLocationLabel(PhoneTransferBatch batch) {
  final destination = batch.direction == PhoneTransferDirection.received
      ? 'your device'
      : 'your laptop';
  return switch (batch.status) {
    PhoneTransferStatus.completed => 'Saved on $destination',
    PhoneTransferStatus.completedWithIssues =>
      'Some files saved on $destination',
    PhoneTransferStatus.preparing ||
    PhoneTransferStatus.queued ||
    PhoneTransferStatus.active ||
    PhoneTransferStatus.paused => 'Saving to $destination',
    PhoneTransferStatus.waitingForSource => 'Waiting for source',
    PhoneTransferStatus.failed => 'Nothing was saved',
    PhoneTransferStatus.cancelled => 'Transfer cancelled',
    PhoneTransferStatus.expired => 'Transfer expired',
  };
}

class _LiveTransferCard extends StatelessWidget {
  const _LiveTransferCard({required this.progress, this.onCancel});

  final PhoneTransferProgress progress;
  final Future<void> Function()? onCancel;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final statusColors = VidyutStatusColors.of(context);
    final isTransferring =
        progress.stage == PhoneTransferProgressStage.transferring;
    final isCompleted = progress.stage == PhoneTransferProgressStage.completed;
    final isTerminal =
        isCompleted || progress.stage == PhoneTransferProgressStage.failed;
    final isPreparing = {
      PhoneTransferProgressStage.preparing,
      PhoneTransferProgressStage.readingSelection,
      PhoneTransferProgressStage.staging,
      PhoneTransferProgressStage.hashing,
      PhoneTransferProgressStage.policyCheck,
    }.contains(progress.stage);
    final title = switch (progress.stage) {
      PhoneTransferProgressStage.preparing => 'Preparing files',
      PhoneTransferProgressStage.readingSelection => 'Reading selection',
      PhoneTransferProgressStage.staging => 'Staging fallback',
      PhoneTransferProgressStage.hashing => 'Verifying',
      PhoneTransferProgressStage.policyCheck => 'Checking requirements',
      PhoneTransferProgressStage.connecting => 'Connecting to your laptop',
      PhoneTransferProgressStage.waitingForLaptop => 'Waiting for your laptop',
      PhoneTransferProgressStage.transferring => 'Sending to your laptop',
      PhoneTransferProgressStage.cancelling => 'Cancelling',
      PhoneTransferProgressStage.waitingForSource => 'Source unavailable',
      PhoneTransferProgressStage.completed => 'Transfer complete',
      PhoneTransferProgressStage.failed => 'Transfer needs attention',
    };
    final fraction = isCompleted ? 1.0 : progress.fraction;
    final preparationTotal = progress.preparationTotalBytes;
    final hasPreparationTotal =
        isPreparing && preparationTotal != null && preparationTotal > 0;
    final progressFraction = hasPreparationTotal
        ? (progress.preparedBytes / preparationTotal).clamp(0.0, 1.0)
        : fraction;
    final stageLabel = isTransferring
        ? 'Transferring'
        : isPreparing
        ? 'Preparing'
        : title;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: isTransferring
            ? statusColors.activeContainer
            : scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isTransferring ? statusColors.active : scheme.outlineVariant,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _FileTypeIcon(
                  kind: progress.currentFilename == null
                      ? FileKind.other
                      : fileKindOf(progress.currentFilename!),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      MiddleEllipsisText(
                        progress.currentFilename ??
                            'Getting the transfer ready',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 3),
                      Text(
                        'Sending to your laptop',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                _StatusBadge(
                  label: stageLabel,
                  color: isTransferring ? statusColors.active : scheme.primary,
                  background: isTransferring
                      ? statusColors.activeContainer
                      : scheme.primaryContainer,
                ),
              ],
            ),
            const SizedBox(height: 18),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  '${(progressFraction * 100).round()}%',
                  style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                    color: isTransferring
                        ? statusColors.active
                        : scheme.primary,
                  ),
                ),
                const Spacer(),
                if (!isTerminal)
                  Text(
                    _remaining(progress.remaining),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: isPreparing && progress.preparationTotalBytes == null
                  ? null
                  : progressFraction,
              minHeight: 8,
              borderRadius: BorderRadius.circular(8),
              color: isTransferring ? statusColors.active : scheme.primary,
              backgroundColor: scheme.surface,
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _ProgressDetail(
                    hasPreparationTotal
                        ? '${_bytes(progress.preparedBytes)} of ${_bytes(preparationTotal)}'
                        : '${_bytes(progress.transferredBytes)} of ${_bytes(progress.totalBytes)}',
                    align: TextAlign.start,
                  ),
                ),
                if (!isTerminal) ...[
                  _ProgressDetail(_rate(progress.bytesPerSecond)),
                  Expanded(
                    child: _ProgressDetail(
                      isPreparing
                          ? _elapsed(progress.preparationElapsed)
                          : _remaining(progress.remaining),
                      align: TextAlign.end,
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 14),
            const Divider(height: 1),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: null,
                    icon: const Icon(Icons.pause, size: 20),
                    label: const Text('Pause'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: onCancel == null
                        ? null
                        : () => unawaited(onCancel!()),
                    icon: const Icon(Icons.close, size: 20),
                    label: const Text('Cancel'),
                    style: FilledButton.styleFrom(
                      backgroundColor: scheme.primary,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({
    required this.label,
    required this.color,
    required this.background,
  });

  final String label;
  final Color color;
  final Color background;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(10),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(color: color),
      ),
    ),
  );
}

class _ProgressDetail extends StatelessWidget {
  const _ProgressDetail(this.text, {this.align = TextAlign.center});

  final String text;
  final TextAlign align;

  @override
  Widget build(BuildContext context) => Text(
    text,
    textAlign: align,
    style: Theme.of(context).textTheme.bodySmall?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w600,
    ),
  );
}

class _EmptyFiles extends StatelessWidget {
  const _EmptyFiles({required this.onSend});

  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(32, 28, 32, 96),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: scheme.primaryContainer,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Padding(
                padding: EdgeInsets.all(28),
                child: Icon(
                  Icons.file_upload_outlined,
                  size: 56,
                  color: scheme.onPrimaryContainer,
                ),
              ),
            ),
            const SizedBox(height: 24),
            Text(
              'Send files between your devices',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: 10),
            Text(
              'Files you send or receive will appear here.\nTransfers stay on your local Wi-Fi.',
              textAlign: TextAlign.center,
              style: Theme.of(
                context,
              ).textTheme.bodyLarge?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: onSend,
              icon: const Icon(Icons.add),
              label: const Text('Send files'),
            ),
            const SizedBox(height: 16),
            Text(
              'You can send multiple files at once.',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _NoResults extends StatelessWidget {
  const _NoResults({required this.onClear});

  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.search_off_outlined,
              size: 48,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(height: 16),
            Text(
              'No transfers found',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(
              'Try another filename or clear the filters.',
              textAlign: TextAlign.center,
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            TextButton(onPressed: onClear, child: const Text('Clear filters')),
          ],
        ),
      ),
    );
  }
}

String _elapsed(Duration? value) {
  if (value == null) return 'starting';
  final seconds = value.inSeconds;
  if (seconds < 60) return '${seconds}s elapsed';
  return '${seconds ~/ 60}m ${seconds % 60}s elapsed';
}

String _failureReason(PhoneTransferFile file) {
  return switch (file.errorCode) {
    'insufficient_storage' => 'The receiver does not have enough storage.',
    'source_unavailable' => 'The selected source is no longer available.',
    'source_permission_denied' =>
      'Permission to read the selected source was denied.',
    'timeout' => 'The transfer timed out. Try again.',
    'hash_mismatch' => 'Integrity verification failed. Try again.',
    'transfer_failed' => file.errorDetail ?? 'The transfer failed.',
    _ => file.errorDetail ?? 'The transfer failed.',
  };
}

String _bytes(int value) {
  if (value < 1024) return '$value B';
  if (value < 1024 * 1024) return '${(value / 1024).toStringAsFixed(1)} KB';
  if (value < 1024 * 1024 * 1024) {
    return '${(value / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(value / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}

String _rate(double? value) {
  if (value == null || value <= 0) return 'Measuring speed';
  return '${_bytes(value.round())}/s';
}

String _remaining(Duration? value) {
  if (value == null) return 'Calculating time left';
  if (value.inMinutes >= 1) {
    final seconds = value.inSeconds.remainder(60);
    return '~${value.inMinutes}m ${seconds}s left';
  }
  return '~${value.inSeconds.clamp(1, 59)} sec left';
}
