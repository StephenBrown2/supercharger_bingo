import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// False when the browser would draw WebGL in software: Mapigrade's map then
/// takes about a second per frame. Chrome flags a blocklisted GPU as a major
/// performance caveat but not SwiftShader, so the renderer name is checked too.
final bool hasHardwareWebGl = () {
  final canvas = web.document.createElement('canvas') as web.HTMLCanvasElement;
  final context = canvas.getContext(
    'webgl2',
    {'failIfMajorPerformanceCaveat': true}.jsify(),
  );
  if (context == null) return false;
  final gl = context as web.WebGL2RenderingContext;
  // RENDERER alone is masked ("WebKit WebGL"); the debug extension unmasks it.
  final info = gl.getExtension('WEBGL_debug_renderer_info');
  final renderer =
      (gl.getParameter(
                info == null
                    ? web.WebGLRenderingContext.RENDERER
                    : web.WEBGL_debug_renderer_info.UNMASKED_RENDERER_WEBGL,
              )
              as JSString?)
          ?.toDart ??
      '';
  // Give the context back: a page may hold only about 16.
  final lose = gl.getExtension('WEBGL_lose_context');
  if (lose != null) (lose as web.WEBGL_lose_context).loseContext();
  return !RegExp(
    'swiftshader|llvmpipe|softpipe|software|basic render',
    caseSensitive: false,
  ).hasMatch(renderer);
}();
