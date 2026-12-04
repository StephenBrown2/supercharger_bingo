import 'package:flutter/services.dart';
import 'package:m3e_floating_toolbar/m3e_floating_toolbar.dart';
import 'package:material_ui/material_ui.dart';

import '../database/database.dart';
import '../services/nearest_site_service.dart';
import '../services/notification_service.dart';
import '../services/sync_service.dart';
import '../theme/app_theme.dart';
import 'map_screen.dart';
import 'settings_screen.dart';
import 'visits_screen.dart';

/// Main app shell with Material 3 bottom navigation
class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  int _selectedIndex = 0;
  bool _showCheckinDrawer = false;
  // Bumped on each visit to the tab, so the list reloads.
  int _visitsOpens = 0;
  final GlobalKey<MapScreenState> _mapKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    final request = NotificationService.instance.openSiteRequest;
    request.addListener(_openRequestedSite);
    // A tap that launched the app is already waiting.
    WidgetsBinding.instance.addPostFrameCallback((_) => _openRequestedSite());
  }

  @override
  void dispose() {
    NotificationService.instance.openSiteRequest.removeListener(
      _openRequestedSite,
    );
    super.dispose();
  }

  void _openRequestedSite() {
    final request = NotificationService.instance.openSiteRequest;
    final site = request.value;
    if (site == null || !mounted) return;
    request.value = null;
    setState(() {
      _selectedIndex = 0;
      _showCheckinDrawer = false;
    });
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _mapKey.currentState?.showSite(site.siteId, checkIn: site.checkIn),
    );
  }

  void _onDrawerClosed() {
    setState(() {
      _showCheckinDrawer = false;
    });
  }

  void _onDestinationSelected(int index) {
    setState(() {
      if (index == 0) {
        // Toggle checkin drawer when "Check-in" is pressed
        _showCheckinDrawer = !_showCheckinDrawer;
        _selectedIndex = 0; // Stay on map screen
      } else {
        // Map, Visits, or Settings. Check-in is the drawer, not a page.
        _selectedIndex = index - 1;
        if (index == 2) _visitsOpens++;
        _showCheckinDrawer = false; // Close drawer when switching away
      }
    });
  }

  /// Back closes the Check-in drawer, then returns to the Map tab, then
  /// closes the app. Pages pushed from a tab, such as Vehicles, pop first.
  Future<void> _onBack(bool didPop, Object? _) async {
    if (didPop) return;
    if (_showCheckinDrawer || _selectedIndex != 0) {
      setState(() {
        _showCheckinDrawer = false;
        _selectedIndex = 0;
      });
      return;
    }
    if (await NearestSiteService.instance.isRunning()) {
      if (!mounted || !await _confirmClose()) return;
    }
    await SystemNavigator.pop();
  }

  Future<bool> _confirmClose() async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Close Supercharger Bingo?'),
          content: const Text(
            'The nearest site Live Update keeps running. Swipe the app away '
            'in Recents to stop it.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Close'),
            ),
          ],
        ),
      ) ??
      false;

  static const _tabs = [
    (icon: Icons.map_outlined, selected: Icons.map, label: 'Map'),
    (icon: Icons.place_outlined, selected: Icons.place, label: 'Visits'),
    (
      icon: Icons.settings_outlined,
      selected: Icons.settings,
      label: 'Settings',
    ),
  ];

  /// Floating tabs beside a separate Check-in button, on the side the user
  /// chose in Settings. Pages scroll underneath it.
  Widget _buildFloatingToolbar(bool checkinButtonLeft) {
    final scheme = Theme.of(context).colorScheme;
    final wide = MediaQuery.sizeOf(context).width >= 600;
    return SafeArea(
      minimum: const EdgeInsets.only(bottom: 16),
      child: Align(
        heightFactor: 1,
        child: M3EFabHorizontalFloatingToolbar(
          expanded: true,
          // The bar and the Check-in button share one shadow depth.
          decoration: const M3EFloatingToolbarDecoration(
            expandedShadowElevation: 3,
          ),
          fabPosition: checkinButtonLeft
              ? M3EFloatingToolbarHorizontalFabPosition.start
              : M3EFloatingToolbarHorizontalFabPosition.end,
          floatingActionButton: FloatingActionButton(
            heroTag: 'checkin',
            tooltip: _showCheckinDrawer ? 'Close check-in' : 'Check-in',
            backgroundColor: scheme.primaryContainer,
            foregroundColor: scheme.onPrimaryContainer,
            elevation: 3,
            onPressed: () => _onDestinationSelected(0),
            child: Icon(_showCheckinDrawer ? Icons.close : Icons.bolt),
          ),
          content: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (i, tab) in _tabs.indexed)
                if (!_showCheckinDrawer && _selectedIndex == i
                    case final selected)
                  Semantics(
                    selected: selected,
                    // Labels beside the icons once there is room, like the
                    // Material 3 flexible navigation bar.
                    child: wide
                        ? TextButton.icon(
                            style: TextButton.styleFrom(
                              shape: const StadiumBorder(),
                              minimumSize: const Size(64, 48),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                              ),
                              backgroundColor: selected
                                  ? scheme.secondaryContainer
                                  : null,
                              foregroundColor: scheme.onSurface,
                            ),
                            icon: Icon(selected ? tab.selected : tab.icon),
                            label: Text(tab.label),
                            onPressed: () => _onDestinationSelected(i + 1),
                          )
                        : IconButton(
                            tooltip: tab.label,
                            isSelected: selected,
                            icon: Icon(tab.icon),
                            selectedIcon: Icon(tab.selected),
                            style: IconButton.styleFrom(
                              shape: const StadiumBorder(),
                              minimumSize: const Size(64, 48),
                              backgroundColor: selected
                                  ? scheme.secondaryContainer
                                  : null,
                              foregroundColor: scheme.onSurface,
                            ),
                            onPressed: () => _onDestinationSelected(i + 1),
                          ),
                  ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appearance = AppearanceScope.of(context);
    final floating = appearance.navigationStyle == NavigationStyle.floating;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: _onBack,
      child: Scaffold(
        extendBody: floating,
        body: Column(
          children: [
            ValueListenableBuilder<bool>(
              valueListenable: SyncService.instance.userImporting,
              builder: (context, importing, child) => importing
                  ? const SafeArea(
                      bottom: false,
                      child: Padding(
                        padding: EdgeInsets.all(8),
                        child: Text('Importing visits in the background'),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            Expanded(
              child: IndexedStack(
                index: _selectedIndex,
                children: [
                  MapScreen(
                    key: _mapKey,
                    showCheckinDrawer: _showCheckinDrawer,
                    onDrawerClosed: _onDrawerClosed,
                  ),
                  VisitsScreen(key: ValueKey(_visitsOpens)),
                  const SettingsScreen(),
                ],
              ),
            ),
          ],
        ),
        bottomNavigationBar: floating
            ? _buildFloatingToolbar(appearance.checkinButtonLeft)
            : NavigationBar(
                selectedIndex: _showCheckinDrawer ? 0 : _selectedIndex + 1,
                onDestinationSelected: _onDestinationSelected,
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.bolt_outlined),
                    selectedIcon: Icon(Icons.bolt),
                    label: 'Check-in',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.map_outlined),
                    selectedIcon: Icon(Icons.map),
                    label: 'Map',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.place_outlined),
                    selectedIcon: Icon(Icons.place),
                    label: 'Visits',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.settings_outlined),
                    selectedIcon: Icon(Icons.settings),
                    label: 'Settings',
                  ),
                ],
              ),
      ),
    );
  }
}
