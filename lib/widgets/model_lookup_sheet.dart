import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../models/ai_model_info.dart';
import '../services/model_catalog_service.dart';
import 'compact_hub_ui.dart';

/// Stateless, keyboard-safe searchable bottom sheet for picking an AI model
/// across both Onboarding and Settings.
class ModelLookupSheet extends StatefulWidget {
  final ModelCatalogResult catalog;
  final String currentModel;
  final String title;
  final bool preserveInitialOrder;
  final Future<ModelCatalogResult> Function()? onRefresh;

  const ModelLookupSheet({
    super.key,
    required this.catalog,
    required this.currentModel,
    required this.title,
    this.preserveInitialOrder = false,
    this.onRefresh,
  });

  static Future<AiModelInfo?> show(
    BuildContext context, {
    required ModelCatalogResult catalog,
    required String currentModel,
    required String title,
    bool preserveInitialOrder = false,
    Future<ModelCatalogResult> Function()? onRefresh,
  }) {
    return HubLayout.showAdaptiveSheet<AiModelInfo>(
      context,
      builder: (_) => ModelLookupSheet(
        catalog: catalog,
        currentModel: currentModel,
        title: title,
        preserveInitialOrder: preserveInitialOrder,
        onRefresh: onRefresh,
      ),
    );
  }

  @override
  State<ModelLookupSheet> createState() => _ModelLookupSheetState();
}

class _ModelLookupSheetState extends State<ModelLookupSheet> {
  final TextEditingController _searchController = TextEditingController();
  late ModelCatalogResult _catalog;
  String _query = '';
  bool _freeOnly = false;
  bool _reasoningOnly = false;
  late ModelLookupSort _sort;
  bool _hasChangedSort = false;
  bool _isRefreshing = false;
  String? _refreshError;

  @override
  void initState() {
    super.initState();
    _catalog = widget.catalog;
    _sort = _defaultSortFor(_catalog);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  ModelLookupSort _defaultSortFor(ModelCatalogResult catalog) {
    return catalog.hasPricingMetadata
        ? ModelLookupSort.priceAsc
        : ModelLookupSort.alphabetical;
  }

  Future<void> _handleRefresh() async {
    final onRefresh = widget.onRefresh;
    if (onRefresh == null || _isRefreshing) return;

    setState(() {
      _isRefreshing = true;
      _refreshError = null;
    });

    try {
      final updated = await onRefresh();
      if (!mounted) return;
      setState(() {
        _catalog = updated;
        if (!updated.hasPricingMetadata) {
          _freeOnly = false;
          if (_sort == ModelLookupSort.priceAsc) {
            _sort = ModelLookupSort.alphabetical;
          }
        }
        if (!updated.hasContextMetadata &&
            _sort == ModelLookupSort.largestContext) {
          _sort = _defaultSortFor(updated);
        }
        if (!updated.hasReasoningMetadata) {
          _reasoningOnly = false;
        }
        if (!_hasChangedSort) {
          _sort = _defaultSortFor(updated);
        }
        _isRefreshing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isRefreshing = false;
        _refreshError = e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');
      });
    }
  }

  void _clearFilters() {
    _searchController.clear();
    setState(() {
      _query = '';
      _freeOnly = false;
      _reasoningOnly = false;
    });
  }

  String _sortLabel(ModelLookupSort sort) {
    switch (sort) {
      case ModelLookupSort.priceAsc:
        return 'Price';
      case ModelLookupSort.largestContext:
        return 'Context';
      case ModelLookupSort.alphabetical:
        return 'A–Z';
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = HubPalette.of(context);
    final media = MediaQuery.of(context);
    final availableHeight =
        media.size.height - media.viewInsets.bottom - media.padding.vertical - 24;
    final sheetMaxHeight = math.min(
      media.size.height * 0.85,
      math.max(140.0, availableHeight),
    );

    final filtered = ModelCatalogService.filterAndSort(
      _catalog,
      query: _query,
      freeOnly: _freeOnly,
      reasoningOnly: _reasoningOnly,
      sort: _sort,
      preserveInputOrder: widget.preserveInitialOrder && !_hasChangedSort,
    );

    final hasActiveFilters =
        _query.trim().isNotEmpty || _freeOnly || _reasoningOnly;

    final availableSorts = <ModelLookupSort>[
      if (_catalog.hasPricingMetadata) ModelLookupSort.priceAsc,
      if (_catalog.hasContextMetadata) ModelLookupSort.largestContext,
      ModelLookupSort.alphabetical,
    ];

    final showControlsBar =
        _catalog.hasPricingMetadata ||
        _catalog.hasReasoningMetadata ||
        availableSorts.length > 1;

    return Padding(
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: sheetMaxHeight),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: palette.textPrimary,
                      ),
                    ),
                  ),
                  if (widget.onRefresh != null)
                    IconButton(
                      tooltip: 'Refresh models',
                      onPressed: _isRefreshing ? null : _handleRefresh,
                      icon: _isRefreshing
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(
                              Icons.refresh_rounded,
                              size: 20,
                              color: palette.textSecondary,
                            ),
                    ),
                  IconButton(
                    tooltip: 'Close',
                    onPressed: () => Navigator.pop(context),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 20,
                      color: palette.textSecondary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _searchController,
                onChanged: (value) => setState(() => _query = value),
                style: TextStyle(fontSize: 13.5, color: palette.textPrimary),
                decoration: palette.inputDecoration(
                  hintText: 'Search model name or ID...',
                  prefixIcon: Icon(
                    Icons.search_rounded,
                    size: 18,
                    color: palette.textSecondary,
                  ),
                  suffixIcon: _query.isNotEmpty
                      ? IconButton(
                          tooltip: 'Clear search',
                          onPressed: () {
                            _searchController.clear();
                            setState(() => _query = '');
                          },
                          icon: Icon(
                            Icons.clear_rounded,
                            size: 18,
                            color: palette.textSecondary,
                          ),
                        )
                      : null,
                ),
              ),
              if (showControlsBar) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            if (_catalog.hasPricingMetadata)
                              Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: FilterChip(
                                  label: const Text(
                                    'Free',
                                    style: TextStyle(fontSize: 12),
                                  ),
                                  selected: _freeOnly,
                                  visualDensity: VisualDensity.compact,
                                  onSelected: (selected) {
                                    setState(() => _freeOnly = selected);
                                  },
                                ),
                              ),
                            if (_catalog.hasReasoningMetadata)
                              FilterChip(
                                label: const Text(
                                  'Reasoning',
                                  style: TextStyle(fontSize: 12),
                                ),
                                selected: _reasoningOnly,
                                visualDensity: VisualDensity.compact,
                                onSelected: (selected) {
                                  setState(() => _reasoningOnly = selected);
                                },
                              ),
                          ],
                        ),
                      ),
                    ),
                    if (availableSorts.length > 1)
                      PopupMenuButton<ModelLookupSort>(
                        initialValue: _sort,
                        tooltip: 'Sort models',
                        onSelected: (value) {
                          setState(() {
                            _sort = value;
                            _hasChangedSort = true;
                          });
                        },
                        itemBuilder: (_) => [
                          for (final sortOption in availableSorts)
                            PopupMenuItem<ModelLookupSort>(
                              value: sortOption,
                              child: Row(
                                children: [
                                  Icon(
                                    _sort == sortOption
                                        ? Icons.check_rounded
                                        : Icons.sort_rounded,
                                    size: 16,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    sortOption == ModelLookupSort.priceAsc
                                        ? 'Lowest Price (Free first)'
                                        : sortOption ==
                                              ModelLookupSort.largestContext
                                        ? 'Largest Context'
                                        : 'A–Z',
                                  ),
                                ],
                              ),
                            ),
                        ],
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: palette.neutralChipBg,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: palette.borderSubtle),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.sort_rounded,
                                size: 15,
                                color: palette.textSecondary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                _sortLabel(_sort),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: palette.textPrimary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ],
              if (_refreshError != null) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: palette.dangerBg,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: palette.dangerFg.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _refreshError!,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: palette.dangerFg,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: _isRefreshing ? null : _handleRefresh,
                        child: const Text('Retry'),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Flexible(
                child: _catalog.models.isEmpty
                    ? Center(
                        child: SingleChildScrollView(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 24),
                            child: Text(
                              'No models returned by this endpoint.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 13,
                                color: palette.textSecondary,
                              ),
                            ),
                          ),
                        ),
                      )
                    : filtered.isEmpty
                    ? Center(
                        child: SingleChildScrollView(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  'No matching models',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: palette.textPrimary,
                                  ),
                                ),
                                if (hasActiveFilters) ...[
                                  const SizedBox(height: 8),
                                  TextButton(
                                    onPressed: _clearFilters,
                                    child: const Text('Clear filters'),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      )
                    : ListView.separated(
                        itemCount: filtered.length,
                        separatorBuilder: (_, __) => Divider(
                          height: 1,
                          color: palette.borderSubtle.withValues(alpha: 0.65),
                        ),
                        itemBuilder: (context, index) {
                          final model = filtered[index];
                          final isSelected =
                              model.id == widget.currentModel.trim();
                          final priceLabel = model.formattedPriceLabel;
                          final contextLabel = model.formattedContextLabel;
                          final showDistinctId = model.name != model.id;
                          final showPills =
                              priceLabel != null ||
                              contextLabel != null ||
                              model.supportsReasoning;

                          return InkWell(
                            onTap: () => Navigator.pop(context, model),
                            borderRadius: BorderRadius.circular(8),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 10,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          model.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: isSelected
                                                ? FontWeight.w700
                                                : FontWeight.w600,
                                            color: isSelected
                                                ? palette.accentFg
                                                : palette.textPrimary,
                                          ),
                                        ),
                                      ),
                                      if (isSelected) ...[
                                        const SizedBox(width: 8),
                                        Icon(
                                          Icons.check_circle_rounded,
                                          size: 18,
                                          color: palette.accentFg,
                                        ),
                                      ],
                                    ],
                                  ),
                                  if (showDistinctId || showPills) ...[
                                    const SizedBox(height: 4),
                                    if (showDistinctId) ...[
                                      Text(
                                        model.id,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontFamily: 'monospace',
                                          color: palette.textSecondary,
                                        ),
                                      ),
                                      if (showPills) const SizedBox(height: 5),
                                    ],
                                    if (showPills)
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 4,
                                        children: [
                                          if (priceLabel != null)
                                            MicroMetaPill(
                                              label: priceLabel,
                                              fg: model.isFree
                                                  ? palette.successFg
                                                  : model.pricingTier ==
                                                        ModelPricingTier.dynamic
                                                  ? palette.warningFg
                                                  : palette.infoFg,
                                              bg: model.isFree
                                                  ? palette.successBg
                                                  : model.pricingTier ==
                                                        ModelPricingTier.dynamic
                                                  ? palette.warningBg
                                                  : palette.infoBg,
                                            ),
                                          if (contextLabel != null)
                                            MicroMetaPill(
                                              label: contextLabel,
                                              fg: palette.textSecondary,
                                              bg: palette.neutralChipBg,
                                            ),
                                          if (model.supportsReasoning)
                                            MicroMetaPill(
                                              label: 'Reasoning',
                                              fg: palette.accentFg,
                                              bg: palette.accentBg,
                                            ),
                                        ],
                                      ),
                                  ],
                                ],
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
