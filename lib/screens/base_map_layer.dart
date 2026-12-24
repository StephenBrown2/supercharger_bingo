import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_map_vector_tiles/flutter_map_vector_tiles.dart' as vt;
import 'package:flutter_mapigrade/flutter_mapigrade.dart';
import 'package:material_ui/material_ui.dart';

import 'map_gpu.dart' if (dart.library.js_interop) 'map_gpu_web.dart';

/// OpenStreetMap vector tiles, in a light or dark style to match the app.
/// [children] are the map's overlay layers.
///
/// Android, iOS, macOS and browsers draw the map on the GPU with MapLibre
/// Native (Mapigrade); overlays sit inside its layer so they stay aligned
/// while the map moves. Linux and Windows, and a browser or device where
/// Mapigrade cannot create a map, draw it in Dart with
/// flutter_map_vector_tiles.
class BaseMapLayer extends StatelessWidget {
  const BaseMapLayer({super.key, required this.children});

  final List<Widget> children;

  // OpenStreetMap's tile policy asks apps to identify themselves. Browsers
  // ignore this and send their own User-Agent.
  static const _userAgent =
      'SuperchargerBingo (bingo.supercharger.checkin; +https://supercharger.bingo)';

  /// Set when Mapigrade could not create a map here, such as a browser with
  /// neither WebGPU nor WebGL2. The map then falls back to Dart rendering.
  static final _mapigradeFailed = ValueNotifier(false);

  static void _onMapigradeError(MapigradeException error) {
    debugPrint('Mapigrade: ${error.message}');
    if (error is MapigradeCreateException) _mapigradeFailed.value = true;
  }

  static String _asset(Brightness brightness) => brightness == Brightness.dark
      ? 'assets/map/eclipse.json'
      : 'assets/map/colorful.json';

  static final _mapigradeStyles = <Brightness, Future<String>>{};

  // The bundled style draws land and roads without waiting for a download.
  // Phones and Macs get the label font from OpenStreetMap. It sends browsers no
  // CORS headers for the font, so there the labels use the system font.
  static Future<String> _mapigradeStyle(
    Brightness brightness,
  ) => _mapigradeStyles[brightness] ??= rootBundle
      .loadString(_asset(brightness))
      .then(
        (json) => jsonEncode({
          ...jsonDecode(json) as Map<String, dynamic>,
          'sprite': 'asset://assets/map/sprites',
          if (!kIsWeb)
            'glyphs':
                'https://vector.openstreetmap.org/styles/shortbread/fonts/{fontstack}/{range}.pbf',
        }),
      );

  static final _styles = <Brightness, Future<vt.Style>>{};

  // The styles are bundled because OpenStreetMap serves them without CORS
  // headers; see assets/map/README.md.
  static Future<vt.Style> _style(Brightness brightness) =>
      _styles[brightness] ??= vt.StyleReader(
        uri: 'asset://${_asset(brightness)}',
        cache: false,
        headers: kIsWeb ? const {} : const {'User-Agent': _userAgent},
      ).read();

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: _mapigradeFailed,
    builder: (context, failed, _) =>
        !failed && MapigradeLayer.isSupported && hasHardwareWebGl
        ? _mapigrade(context)
        : _vectorTiles(context),
  );

  Widget _mapigrade(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    return FutureBuilder<String>(
      future: _mapigradeStyle(brightness),
      builder: (context, snapshot) {
        final style = snapshot.data;
        // The asset loads within a frame or two. Showing the overlays
        // meanwhile would build them twice and blink the markers.
        if (style == null) return const SizedBox.shrink();
        return MapigradeLayer(
          style: StyleSource.json(style),
          defaultUserAgent: _userAgent,
          onError: _onMapigradeError,
          children: children,
        );
      },
    );
  }

  Widget _vectorTiles(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    return Stack(
      children: [
        FutureBuilder<vt.Style>(
          key: ValueKey(brightness),
          future: _style(brightness),
          builder: (context, snapshot) {
            final style = snapshot.data;
            if (style == null) return const SizedBox.shrink();
            return vt.VectorTileLayer(
              theme: style.theme,
              tileProviders: style.providers,
              sprites: style.sprites,
            );
          },
        ),
        ...children,
      ],
    );
  }
}
