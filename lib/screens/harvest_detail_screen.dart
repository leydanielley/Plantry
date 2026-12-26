// =============================================
// GROWLOG - Harvest Detail Screen
// =============================================

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:growlog_app/models/harvest.dart';
import 'package:growlog_app/models/room.dart';
import 'package:growlog_app/repositories/interfaces/i_harvest_repository.dart';
import 'package:growlog_app/repositories/interfaces/i_plant_repository.dart';
import 'package:growlog_app/repositories/interfaces/i_room_repository.dart';
import 'package:growlog_app/services/interfaces/i_harvest_service.dart';
import 'package:growlog_app/services/harvest_service.dart';
import 'package:growlog_app/screens/edit_harvest_screen.dart';
import 'package:growlog_app/screens/harvest_drying_screen.dart';
import 'package:growlog_app/screens/harvest_curing_screen.dart';
import 'package:growlog_app/di/service_locator.dart';
import 'package:growlog_app/widgets/plantry_scaffold.dart';
import 'package:growlog_app/widgets/plantry_card.dart';
import 'package:growlog_app/widgets/plantry_button.dart';
import 'package:growlog_app/theme/design_tokens.dart';
import 'package:growlog_app/utils/app_messages.dart';
import 'package:growlog_app/utils/translations.dart';

class HarvestDetailScreen extends StatefulWidget {
  final int harvestId;
  const HarvestDetailScreen({super.key, required this.harvestId});

  @override
  State<HarvestDetailScreen> createState() => _HarvestDetailScreenState();
}

class _HarvestDetailScreenState extends State<HarvestDetailScreen> {
  final IHarvestRepository _harvestRepo = getIt<IHarvestRepository>();
  final IHarvestService _harvestService = getIt<IHarvestService>();
  final IPlantRepository _plantRepo = getIt<IPlantRepository>();
  final IRoomRepository _roomRepo = getIt<IRoomRepository>();
  final TextEditingController _reopenReasonController = TextEditingController();

  Harvest? _harvest;
  Map<String, dynamic>? _harvestWithPlant;
  Room? _room;
  bool _isLoading = true;
  late AppTranslations _t;

  @override
  void initState() {
    super.initState();
    _loadHarvest();
  }

  @override
  void dispose() {
    _reopenReasonController.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _t = AppTranslations(Localizations.localeOf(context).languageCode);
  }

  Future<void> _loadHarvest() async {
    if (!mounted) {
      return;
    }
    setState(() => _isLoading = true);
    try {
      final hwp = await _harvestRepo.getHarvestWithPlant(widget.harvestId);
      final h = await _harvestRepo.getHarvestById(widget.harvestId);
      Room? room;
      if (hwp != null) {
        final plantId = hwp['plant_id'] as int?;
        if (plantId != null) {
          final plant = await _plantRepo.findById(plantId);
          if (plant != null) {
            final roomId = plant.roomId;
            if (roomId != null) {
              room = await _roomRepo.findById(roomId);
            }
          }
        }
      }
      if (mounted) {
        setState(() {
          _harvest = h;
          _harvestWithPlant = hwp;
          _room = room;
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Scaffold(
        backgroundColor: DT.canvas,
        body: Center(child: CircularProgressIndicator(color: DT.accent)),
      );
    }
    if (_harvest == null) {
      return Scaffold(
        backgroundColor: DT.canvas,
        body: Center(
          child: Text(
            _t['harvest_not_found'],
            style: const TextStyle(color: DT.textPrimary),
          ),
        ),
      );
    }

    return PlantryScaffold(
      title: _t['harvest_detail_details_title'],
      actions: [
        IconButton(
          icon: const Icon(Icons.edit, color: DT.textPrimary),
          onPressed: () async {
            await Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => EditHarvestScreen(harvest: _harvest!),
              ),
            );
            if (mounted) {
              _loadHarvest();
            }
          },
        ),
        IconButton(
          icon: const Icon(Icons.delete, color: DT.error),
          onPressed: _delete,
        ),
      ],
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 100),
        child: Column(
          children: [
            _buildPlantHeader(),
            const SizedBox(height: 16),
            _buildStatusCard(),
            const SizedBox(height: 16),
            _buildActions(),
            const SizedBox(height: 16),
            _buildSection(_t['harvest_weight_section'], Icons.scale, [
              _row(
                _t['harvest_wet_weight'],
                '${_harvest!.wetWeight?.toStringAsFixed(1) ?? "—"}g',
              ),
              _row(
                _t['harvest_dry_weight'],
                '${_harvest!.dryWeight?.toStringAsFixed(1) ?? "—"}g',
              ),
              if (_harvest!.weightLossPercentage != null)
                _row(
                  _t['harvest_weight_loss'],
                  '${_harvest!.weightLossPercentage!.toStringAsFixed(1)}%',
                  highlight: true,
                ),
            ]),
            if (_harvest!.dryWeight != null &&
                _room != null &&
                (_room!.area > 0 ||
                    (_room!.lightWatts != null && _room!.lightWatts! > 0))) ...[
              const SizedBox(height: 16),
              _buildSection(_t['harvest_yield_section'], Icons.bar_chart, [
                if (_room!.area > 0)
                  _row(
                    _t['harvest_yield_per_sqm'],
                    '${(_harvest!.dryWeight! / _room!.area).toStringAsFixed(1)} g/m²',
                    highlight: true,
                  ),
                if (_room!.lightWatts != null && _room!.lightWatts! > 0)
                  _row(
                    _t['yield_per_watt_label'],
                    '${(_harvest!.dryWeight! / _room!.lightWatts!).toStringAsFixed(1)} ${_t['yield_per_watt']}',
                    highlight: true,
                  ),
              ]),
            ],
            const SizedBox(height: 16),
            _buildSection(_t['harvest_drying_section'], Icons.dry_cleaning, [
              _row(_t['harvest_start'], _format(_harvest!.dryingStartDate)),
              _row(_t['harvest_end'], _format(_harvest!.dryingEndDate)),
              _row(_t['harvest_status'], _harvest!.dryingStatus),
            ]),
            const SizedBox(height: 16),
            _buildSection(_t['harvest_curing_section'], Icons.inventory_2, [
              _row(_t['harvest_start'], _format(_harvest!.curingStartDate)),
              _row(_t['harvest_end'], _format(_harvest!.curingEndDate)),
              _row(_t['harvest_status'], _harvest!.curingStatus),
            ]),
          ],
        ),
      ),
    );
  }

  Widget _buildPlantHeader() {
    return PlantryCard(
      child: Row(
        children: [
          const Icon(Icons.grass_rounded, color: DT.success, size: 40),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _harvestWithPlant?['plant_name'] ?? _t['plant'],
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: DT.textPrimary,
                  ),
                ),
                Text(
                  _harvestWithPlant?['plant_strain'] ?? _t['unknown_strain'],
                  style: const TextStyle(fontSize: 14, color: DT.textSecondary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusCard() {
    final status = _harvest!.isComplete
        ? _t['harvest_detail_status_complete']
        : (_harvest!.curingStartDate != null
              ? _t['in_curing']
              : _t['in_drying']);
    final color = _harvest!.isComplete
        ? DT.success
        : (_harvest!.curingStartDate != null ? DT.info : DT.warning);

    return PlantryCard(
      child: Row(
        children: [
          Icon(Icons.info_outline, color: color),
          const SizedBox(width: 12),
          Text(
            status,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
          const Spacer(),
          Text(
            DateFormat('dd.MM.yyyy').format(_harvest!.harvestDate),
            style: const TextStyle(color: DT.textTertiary, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildActions() {
    final isCured = HarvestService.phaseOf(_harvest!) == HarvestPhase.cured;
    return Column(
      children: [
        PlantryButton(
          label: _t['harvest_detail_action_edit_drying'],
          icon: Icons.dry_cleaning,
          onPressed: () async {
            await Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) =>
                    HarvestDryingScreen(harvestId: widget.harvestId),
              ),
            );
            if (mounted) {
              _loadHarvest();
            }
          },
          fullWidth: true,
          isPrimary: false,
        ),
        const SizedBox(height: 8),
        if (_harvest!.dryingEndDate != null)
          PlantryButton(
            label: _t['harvest_detail_action_edit_curing'],
            icon: Icons.inventory_2,
            onPressed: () async {
              await Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) =>
                      HarvestCuringScreen(harvestId: widget.harvestId),
                ),
              );
              if (mounted) {
                _loadHarvest();
              }
            },
            fullWidth: true,
            isPrimary: false,
          ),
        if (isCured) ...[
          const SizedBox(height: 8),
          PlantryButton(
            key: const Key('btn_reopen_curing'),
            label: _t['harvest_reopen_action'],
            icon: Icons.lock_open,
            onPressed: _reopenCuring,
            fullWidth: true,
            isPrimary: false,
          ),
        ],
      ],
    );
  }

  Future<void> _reopenCuring() async {
    _reopenReasonController.clear();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: DT.elevated,
        title: Text(
          _t['harvest_reopen_title'],
          style: const TextStyle(color: DT.textPrimary),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _t['harvest_reopen_message'],
              style: const TextStyle(color: DT.textSecondary),
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _reopenReasonController,
              style: const TextStyle(color: DT.textPrimary),
              decoration: InputDecoration(
                labelText: _t['harvest_reopen_reason_label'],
                hintText: _t['harvest_reopen_reason_hint'],
                floatingLabelBehavior: FloatingLabelBehavior.always,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(
              _t['cancel'],
              style: const TextStyle(color: DT.textSecondary),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              _t['harvest_reopen_confirm'],
              style: const TextStyle(color: DT.accent),
            ),
          ),
        ],
      ),
    );

    if (confirmed != true || _harvest == null) {
      return;
    }

    try {
      await _harvestService.reopenHarvest(
        _harvest!,
        reason: _reopenReasonController.text,
      );
      if (!mounted) {
        return;
      }
      AppMessages.showSuccess(context, _t['harvest_reopen_success']);
      await _loadHarvest();
    } catch (e) {
      if (!mounted) {
        return;
      }
      AppMessages.showError(context, '${_t['error']}: $e');
    }
  }

  Widget _buildSection(String title, IconData icon, List<Widget> children) {
    return PlantryCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: DT.accent),
              const SizedBox(width: 8),
              Text(
                title,
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  color: DT.textPrimary,
                ),
              ),
            ],
          ),
          const Divider(height: 24, color: DT.border),
          ...children,
        ],
      ),
    );
  }

  Widget _row(String l, String v, {bool highlight = false}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            l,
            style: const TextStyle(fontSize: 13, color: DT.textSecondary),
          ),
          Text(
            v,
            style: TextStyle(
              fontSize: 14,
              fontWeight: highlight ? FontWeight.bold : FontWeight.w500,
              color: highlight ? DT.error : DT.textPrimary,
            ),
          ),
        ],
      ),
    );
  }

  String _format(DateTime? d) =>
      d != null ? DateFormat('dd.MM.yyyy').format(d) : '—';

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: DT.elevated,
        title: Text(
          _t['delete_confirm'],
          style: const TextStyle(color: DT.textPrimary),
        ),
        content: Text(
          _t['delete_harvest_confirm'],
          style: const TextStyle(color: DT.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(
              _t['cancel'],
              style: const TextStyle(color: DT.textSecondary),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(_t['delete'], style: const TextStyle(color: DT.error)),
          ),
        ],
      ),
    );
    if (ok == true) {
      await _harvestRepo.deleteHarvest(widget.harvestId);
      if (!mounted) {
        return;
      }
      Navigator.pop(context, true);
    }
  }
}
