import 'package:flutter/material.dart';
import 'package:installed_apps/app_info.dart';
import '../services/app_launcher_service.dart';
import 'compact_hub_ui.dart';

/// Shared searchable multi-app selector supporting installed apps and manual package IDs.
class InstalledAppPickerDialog {
  InstalledAppPickerDialog._();

  static Future<List<String>?> show(
    BuildContext context, {
    required List<String> initialSelectedPackages,
    String title = 'Select Target Apps',
    String manualHint = 'Or enter package (e.g. com.whatsapp)',
    Future<List<AppInfo>> Function()? loadApps,
  }) async {
    final palette = HubPalette.of(context);
    final current = initialSelectedPackages.toSet();
    final apps = await (loadApps ?? AppLauncherService().getInstalledApps)();
    if (!context.mounted) return null;

    final customCtrl = TextEditingController();
    var search = '';
    final selected = Set<String>.from(current);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final filtered = apps.where((app) {
            if (search.trim().isEmpty) return true;
            final q = search.toLowerCase();
            return app.name.toLowerCase().contains(q) ||
                app.packageName.toLowerCase().contains(q);
          }).toList();

          return AlertDialog(
            title: Text(title),
            content: SizedBox(
              width: 460,
              height: 380,
              child: Column(
                children: [
                  TextField(
                    decoration: palette.inputDecoration(
                      prefixIcon: const Icon(Icons.search_rounded, size: 18),
                      hintText: 'Search installed apps...',
                    ),
                    onChanged: (v) => setDialogState(() => search = v),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: customCtrl,
                          decoration: palette.inputDecoration(
                            hintText: manualHint,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: Icon(
                          Icons.add_circle_outline,
                          color: palette.accentFg,
                        ),
                        onPressed: () {
                          final pkg = customCtrl.text.trim();
                          if (pkg.isNotEmpty) {
                            setDialogState(() {
                              selected.add(pkg);
                              customCtrl.clear();
                            });
                          }
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: filtered.isEmpty
                        ? Center(
                            child: Text(
                              'No installed apps found. You can add package IDs manually above.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12,
                                color: palette.textSecondary,
                              ),
                            ),
                          )
                        : ListView.builder(
                            itemCount: filtered.length,
                            itemBuilder: (_, i) {
                              final app = filtered[i];
                              final checked =
                                  selected.contains(app.packageName);
                              return CheckboxListTile(
                                dense: true,
                                value: checked,
                                title: Text(
                                  app.name,
                                  style: const TextStyle(fontSize: 13),
                                ),
                                subtitle: Text(
                                  app.packageName,
                                  style: const TextStyle(fontSize: 11),
                                ),
                                onChanged: (v) {
                                  setDialogState(() {
                                    if (v == true) {
                                      selected.add(app.packageName);
                                    } else {
                                      selected.remove(app.packageName);
                                    }
                                  });
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: palette.filledPrimaryBg,
                  foregroundColor: palette.filledPrimaryFg,
                ),
                onPressed: () => Navigator.pop(ctx, true),
                child: Text('Apply (${selected.length})'),
              ),
            ],
          );
        },
      ),
    );
    customCtrl.dispose();

    if (confirmed == true) {
      return selected.toList()..sort();
    }
    return null;
  }
}
