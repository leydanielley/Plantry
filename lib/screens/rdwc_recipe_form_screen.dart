// =============================================
// GROWLOG - RDWC Recipe Form Screen
// =============================================

import 'package:flutter/material.dart';
import 'package:growlog_app/widgets/plantry_scaffold.dart';
import 'package:growlog_app/models/rdwc_recipe.dart';
import 'package:growlog_app/models/enums.dart';
import 'package:growlog_app/models/fertilizer.dart';
import 'package:growlog_app/repositories/interfaces/i_rdwc_repository.dart';
import 'package:growlog_app/repositories/interfaces/i_settings_repository.dart';
import 'package:growlog_app/repositories/interfaces/i_fertilizer_repository.dart';
import 'package:growlog_app/utils/translations.dart';
import 'package:growlog_app/utils/app_messages.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/utils/safe_parsers.dart';
import 'package:growlog_app/di/service_locator.dart';
import 'package:growlog_app/theme/design_tokens.dart';

class RdwcRecipeFormScreen extends StatefulWidget {
  final RdwcRecipe? recipe;

  const RdwcRecipeFormScreen({super.key, this.recipe});

  @override
  State<RdwcRecipeFormScreen> createState() => _RdwcRecipeFormScreenState();
}

class _RdwcRecipeFormScreenState extends State<RdwcRecipeFormScreen> {
  final _formKey = GlobalKey<FormState>();
  final IRdwcRepository _rdwcRepo = getIt<IRdwcRepository>();
  final ISettingsRepository _settingsRepo = getIt<ISettingsRepository>();
  final IFertilizerRepository _fertilizerRepo = getIt<IFertilizerRepository>();

  late TextEditingController _nameController;
  late TextEditingController _descriptionController;
  late TextEditingController _targetEcController;
  late TextEditingController _targetPhController;

  late AppTranslations _t;
  List<Fertilizer> _availableFertilizers = [];
  final List<_RecipeFertilizerEntry> _addedFertilizers = [];
  PlantPhase? _selectedPhase;
  bool _isLoading = true;
  bool _isSaving = false;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.recipe?.name ?? '');
    _descriptionController = TextEditingController(
      text: widget.recipe?.description ?? '',
    );
    _targetEcController = TextEditingController(
      text: widget.recipe?.targetEc != null
          ? widget.recipe!.targetEc.toString()
          : '',
    );
    _targetPhController = TextEditingController(
      text: widget.recipe?.targetPh != null
          ? widget.recipe!.targetPh.toString()
          : '',
    );
    _selectedPhase = widget.recipe?.phase;
    _loadData();
  }

  Future<void> _loadData() async {
    try {
      final settings = await _settingsRepo.getSettings();
      final fertilizers = await _fertilizerRepo.findAll();

      // Load existing recipe fertilizers if editing
      if (widget.recipe != null && widget.recipe!.id != null) {
        final recipeFerts = await _rdwcRepo.getRecipeFertilizers(
          widget.recipe!.id!,
        );
        for (final rf in recipeFerts) {
          final fert = await _fertilizerRepo.findById(rf.fertilizerId);
          if (fert != null) {
            _addedFertilizers.add(
              _RecipeFertilizerEntry(
                fertilizer: fert,
                mlPerLiterController: TextEditingController(
                  text: rf.mlPerLiter.toString(),
                ),
              ),
            );
          }
        }
      }

      if (mounted) {
        setState(() {
          _t = AppTranslations(settings.language);
          _availableFertilizers = fertilizers;
          _isLoading = false;
        });
      }
    } catch (e) {
      AppLogger.error('RdwcRecipeFormScreen', 'Error loading data', e);
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _descriptionController.dispose();
    _targetEcController.dispose();
    _targetPhController.dispose();
    for (final entry in _addedFertilizers) {
      entry.mlPerLiterController.dispose();
    }
    super.dispose();
  }

  void _addFertilizer(Fertilizer fertilizer) {
    setState(() {
      _addedFertilizers.add(
        _RecipeFertilizerEntry(
          fertilizer: fertilizer,
          mlPerLiterController: TextEditingController(),
        ),
      );
    });
  }

  void _removeFertilizer(int index) {
    setState(() {
      _addedFertilizers[index].mlPerLiterController.dispose();
      _addedFertilizers.removeAt(index);
    });
  }

  Future<void> _save() async {
    if (_formKey.currentState?.validate() != true) return;

    if (_addedFertilizers.isEmpty) {
      AppMessages.showError(context, _t['recipe_needs_fertilizers']);
      return;
    }

    // Validate all fertilizer amounts
    for (final entry in _addedFertilizers) {
      final amount = SafeParsers.parseUserDouble(
        entry.mlPerLiterController.text,
      );
      if (amount == null || amount <= 0) {
        AppMessages.showError(context, _t['invalid_fertilizer_amounts']);
        return;
      }
    }

    setState(() => _isSaving = true);

    try {
      final targetEc = _targetEcController.text.isNotEmpty
          ? SafeParsers.parseUserDouble(_targetEcController.text)
          : null;
      final targetPh = _targetPhController.text.isNotEmpty
          ? SafeParsers.parseUserDouble(_targetPhController.text)
          : null;

      // Create/update recipe
      final recipe = RdwcRecipe(
        id: widget.recipe?.id,
        name: _nameController.text,
        description: _descriptionController.text.isNotEmpty
            ? _descriptionController.text
            : null,
        targetEc: targetEc,
        targetPh: targetPh,
        phase: _selectedPhase,
      );

      final recipeId = widget.recipe == null
          ? await _rdwcRepo.createRecipe(recipe)
          : await _rdwcRepo.updateRecipe(recipe);

      // Save fertilizers
      // Delete existing if updating
      if (widget.recipe != null && widget.recipe!.id != null) {
        final existingFerts = await _rdwcRepo.getRecipeFertilizers(
          widget.recipe!.id!,
        );
        for (final fert in existingFerts) {
          if (fert.id != null) {
            await _rdwcRepo.deleteRecipeFertilizer(fert.id!);
          }
        }
      }

      // Add new fertilizers
      for (final entry in _addedFertilizers) {
        // ✅ CRITICAL FIX: Use tryParse to prevent crash on invalid input
        final amount =
            SafeParsers.parseUserDouble(entry.mlPerLiterController.text) ?? 0.0;
        final recipeFert = RecipeFertilizer(
          recipeId: recipeId,
          fertilizerId: entry.fertilizer.id!,
          mlPerLiter: amount,
        );
        await _rdwcRepo.createRecipeFertilizer(recipeFert);
      }

      if (mounted) {
        Navigator.of(context).pop(true);
        AppMessages.showSuccess(
          context,
          widget.recipe == null ? _t['recipe_created'] : _t['recipe_updated'],
        );
      }
    } catch (e) {
      AppLogger.error('RdwcRecipeFormScreen', 'Error saving recipe', e);
      if (mounted) {
        setState(() => _isSaving = false);
        AppMessages.showError(context, _t['error_saving_recipe']);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return Scaffold(
        appBar: AppBar(),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    return PlantryScaffold(
      title: widget.recipe == null ? _t['create_recipe'] : _t['edit_recipe'],
      body: Form(
        key: _formKey,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Info Card
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: DT.secondary.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: DT.secondary.withValues(alpha: 0.3),
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.info_outline,
                      size: 16,
                      color: DT.secondary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _t['recipe_info_hint'],
                        style: const TextStyle(
                          fontSize: 12,
                          color: DT.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),

              // Basic Info
              Text(
                _t['basic_info'],
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _nameController,
                decoration: InputDecoration(
                  labelText: _t['recipe_name'],
                  hintText: _t['recipe_name_hint'],
                  prefixIcon: const Icon(Icons.science),
                  border: const OutlineInputBorder(),
                ),
                validator: (value) {
                  if (value == null || value.trim().isEmpty) {
                    return _t['recipe_name_required'];
                  }
                  return null;
                },
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _descriptionController,
                decoration: InputDecoration(
                  labelText: _t['description'],
                  hintText: _t['recipe_description_hint'],
                  prefixIcon: const Icon(Icons.notes),
                  border: const OutlineInputBorder(),
                ),
                maxLines: 2,
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<PlantPhase?>(
                initialValue: _selectedPhase,
                decoration: InputDecoration(
                  labelText: _t['recipe_phase'],
                  prefixIcon: const Icon(Icons.eco),
                  border: const OutlineInputBorder(),
                ),
                items: [
                  DropdownMenuItem<PlantPhase?>(
                    value: null,
                    child: Text(_t['recipe_phase_any']),
                  ),
                  ...PlantPhase.values
                      .where(
                        (p) =>
                            p != PlantPhase.archived && p != PlantPhase.unknown,
                      )
                      .map(
                        (p) => DropdownMenuItem<PlantPhase?>(
                          value: p,
                          child: Text(p.displayName),
                        ),
                      ),
                ],
                onChanged: (value) {
                  setState(() => _selectedPhase = value);
                },
              ),
              const SizedBox(height: 24),

              // Target Values
              Text(
                _t['target_values'],
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextFormField(
                      controller: _targetEcController,
                      decoration: InputDecoration(
                        labelText: _t['target_ec'],
                        hintText: _t['target_ec_hint'],
                        prefixIcon: const Icon(Icons.analytics),
                        suffixText: 'mS/cm',
                        border: const OutlineInputBorder(),
                      ),
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      validator: (value) {
                        if (value != null && value.isNotEmpty) {
                          final number = SafeParsers.parseUserDouble(value);
                          if (number == null || number < 0) {
                            return _t['invalid_number'];
                          }
                        }
                        return null;
                      },
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextFormField(
                      controller: _targetPhController,
                      decoration: InputDecoration(
                        labelText: _t['target_ph'],
                        hintText: _t['target_ph_hint'],
                        prefixIcon: const Icon(Icons.water_drop),
                        border: const OutlineInputBorder(),
                      ),
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      validator: (value) {
                        if (value != null && value.isNotEmpty) {
                          final number = SafeParsers.parseUserDouble(value);
                          if (number == null || number < 0 || number > 14) {
                            return _t['invalid_ph'];
                          }
                        }
                        return null;
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 24),

              // Fertilizers Section
              Row(
                children: [
                  Text(
                    _t['fertilizers'],
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (_addedFertilizers.isEmpty)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: DT.error.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        _t['required'],
                        style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          color: DT.error,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),

              // Added Fertilizers List
              ..._addedFertilizers.asMap().entries.map((entry) {
                final index = entry.key;
                final fertEntry = entry.value;
                return _buildFertilizerCard(fertEntry, index);
              }),

              // Add Fertilizer Button
              if (_availableFertilizers.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: _showAddFertilizerDialog,
                  icon: const Icon(Icons.add_circle_outline),
                  label: Text(_t['add_fertilizer']),
                ),

              const SizedBox(height: 24),

              // Save Button
              ElevatedButton.icon(
                onPressed: _isSaving ? null : _save,
                icon: _isSaving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save),
                label: Text(_isSaving ? _t['saving'] : _t['save']),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFertilizerCard(_RecipeFertilizerEntry entry, int index) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.local_florist, color: DT.success, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    entry.fertilizer.name,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 14,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.delete, size: 20),
                  onPressed: () => _removeFertilizer(index),
                  color: DT.error,
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextFormField(
              controller: entry.mlPerLiterController,
              decoration: InputDecoration(
                labelText: _t['amount_per_liter'],
                hintText: _t['fertilizer_amount_hint'],
                suffixText: 'ml/L',
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              validator: (value) {
                if (value == null || value.isEmpty) {
                  return _t['amount_required'];
                }
                final number = SafeParsers.parseUserDouble(value);
                if (number == null || number <= 0) {
                  return _t['invalid_amount'];
                }
                return null;
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showAddFertilizerDialog() async {
    // Filter out already added fertilizers
    final availableToAdd = _availableFertilizers.where((fert) {
      return !_addedFertilizers.any((entry) => entry.fertilizer.id == fert.id);
    }).toList();

    if (availableToAdd.isEmpty) {
      AppMessages.showInfo(context, _t['all_fertilizers_added']);
      return;
    }

    final selected = await showDialog<Fertilizer>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(_t['select_fertilizer']),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: availableToAdd.length,
            itemBuilder: (context, index) {
              final fertilizer = availableToAdd[index];
              return ListTile(
                leading: const Icon(Icons.local_florist),
                title: Text(fertilizer.name),
                subtitle: fertilizer.npk != null
                    ? Text('${_t['fertilizer_npk_label']}: ${fertilizer.npk}')
                    : null,
                onTap: () => Navigator.pop(context, fertilizer),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(_t['cancel']),
          ),
        ],
      ),
    );

    if (selected != null) {
      _addFertilizer(selected);
    }
  }
}

// Helper class to track fertilizers being added to recipe
class _RecipeFertilizerEntry {
  final Fertilizer fertilizer;
  final TextEditingController mlPerLiterController;

  _RecipeFertilizerEntry({
    required this.fertilizer,
    required this.mlPerLiterController,
  });
}
