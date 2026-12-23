import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/libs/canvas_host.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/host_store.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/import_context.dart';
import 'package:image/image.dart' as img;

/// Maximum permitted width or height (in pixels) for Aidoku canvas surfaces and
/// decoded images.
const int maxCanvasDimension = 8192;

/// Maximum permitted total pixel area (`width * height`) for Aidoku canvas
/// surfaces and decoded images (16 megapixels ≈ 64 MiB RGBA).
const int maxCanvasPixels = 16 * 1024 * 1024;

const int _maxEncodedImageBytes = 64 * 1024 * 1024;

bool _isValidCanvasSize(int width, int height) =>
    width > 0 &&
    height > 0 &&
    width <= maxCanvasDimension &&
    height <= maxCanvasDimension &&
    width * height <= maxCanvasPixels;

int? _validDimension(double value) {
  if (!value.isFinite) return null;
  if (value <= 0 || value > maxCanvasDimension) return null;
  final int n = value.toInt();
  return (n > 0 && n <= maxCanvasDimension) ? n : null;
}

int? _finiteInt(double value) {
  if (!value.isFinite) return null;
  if (value < -1000000 || value > 1000000) return null;
  return value.toInt();
}

int? _finiteColorChannel(double value) {
  if (!value.isFinite) return null;
  return (value * 255).round().clamp(0, 255);
}

/// `canvas` module host imports.
Map<String, Function> buildCanvasImports(ImportContext ctx) => <String, Function>{
  'new_context': (double width, double height) {
    try {
      final int? w = _validDimension(width);
      final int? h = _validDimension(height);
      if (w == null || h == null || !_isValidCanvasSize(w, h)) {
        ctx.onLog?.call('[aidoku] canvas::new_context: invalid dimensions ($width x $height)');
        return -1;
      }
      final image = img.Image(
        width: w,
        height: h,
        numChannels: 4,
      );
      return ctx.store.add(CanvasContextResource(image));
    } on Object catch (e) {
      ctx.onLog?.call('[aidoku] canvas::new_context: $e');
      return -1;
    }
  },
  'set_transform':
      (
        int ctxRid,
        double tx,
        double ty,
        double sx,
        double sy,
        double angle,
      ) {
        try {
          final CanvasContextResource? c = ctx.store.get<CanvasContextResource>(ctxRid);
          if (c == null) return -1;
          if (!tx.isFinite || !ty.isFinite || !sx.isFinite || !sy.isFinite || !angle.isFinite) {
            return -1;
          }
          c.tx = tx;
          c.ty = ty;
          c.sx = sx;
          c.sy = sy;
          c.angle = angle;
          return 0;
        } on Object catch (e) {
          ctx.onLog?.call('[aidoku] canvas::set_transform: $e');
          return -1;
        }
      },
  'draw_image':
      (
        int ctxRid,
        int imgRid,
        double dx,
        double dy,
        double dw,
        double dh,
      ) {
        try {
          final CanvasContextResource? c = ctx.store.get<CanvasContextResource>(ctxRid);
          final ImageResource? src = ctx.store.get<ImageResource>(imgRid);
          if (c == null || src == null) return -1;
          final int? dstX = _finiteInt(dx);
          final int? dstY = _finiteInt(dy);
          final int? dstW = _validDimension(dw);
          final int? dstH = _validDimension(dh);
          if (dstX == null || dstY == null || dstW == null || dstH == null || !_isValidCanvasSize(dstW, dstH)) {
            return -1;
          }
          img.compositeImage(
            c.image,
            src.image,
            dstX: dstX,
            dstY: dstY,
            dstW: dstW,
            dstH: dstH,
            blend: img.BlendMode.direct,
          );
          return 0;
        } on Object catch (e) {
          ctx.onLog?.call('[aidoku] canvas::draw_image: $e');
          return -1;
        }
      },
  'copy_image':
      (
        int ctxRid,
        int imgRid,
        double sx,
        double sy,
        double sw,
        double sh,
        double dx,
        double dy,
        double dw,
        double dh,
      ) {
        try {
          final CanvasContextResource? c = ctx.store.get<CanvasContextResource>(ctxRid);
          final ImageResource? src = ctx.store.get<ImageResource>(imgRid);
          if (c == null || src == null) return -1;
          final int? srcX = _finiteInt(sx);
          final int? srcY = _finiteInt(sy);
          final int? srcW = _validDimension(sw);
          final int? srcH = _validDimension(sh);
          final int? dstX = _finiteInt(dx);
          final int? dstY = _finiteInt(dy);
          final int? dstW = _validDimension(dw);
          final int? dstH = _validDimension(dh);
          if (srcX == null ||
              srcY == null ||
              srcW == null ||
              srcH == null ||
              dstX == null ||
              dstY == null ||
              dstW == null ||
              dstH == null ||
              !_isValidCanvasSize(srcW, srcH) ||
              !_isValidCanvasSize(dstW, dstH)) {
            return -1;
          }
          img.compositeImage(
            c.image,
            src.image,
            srcX: srcX,
            srcY: srcY,
            srcW: srcW,
            srcH: srcH,
            dstX: dstX,
            dstY: dstY,
            dstW: dstW,
            dstH: dstH,
            blend: img.BlendMode.direct,
          );
          return 0;
        } on Object catch (e) {
          ctx.onLog?.call('[aidoku] canvas::copy_image: $e');
          return -1;
        }
      },
  'fill': (int ctxRid, int pathPtr, double r, double g, double b, double a) {
    try {
      final CanvasContextResource? c = ctx.store.get<CanvasContextResource>(ctxRid);
      if (c == null) return -1;
      if (!r.isFinite || !g.isFinite || !b.isFinite || !a.isFinite) return -1;
      final Uint8List postcard = readEncodedPostcard(ctx.runner, pathPtr);
      if (postcard.isEmpty) return -1;
      final List<PathOp> ops = deserializePathOps(postcard);
      fillPath(c.image, ops, r, g, b, a);
      return 0;
    } on Object catch (e) {
      ctx.onLog?.call('[aidoku] canvas::fill: $e');
      return -1;
    }
  },
  'stroke': (int ctxRid, int pathPtr, int stylePtr) {
    try {
      final CanvasContextResource? c = ctx.store.get<CanvasContextResource>(ctxRid);
      if (c == null) return -1;
      final Uint8List pathPostcard = readEncodedPostcard(ctx.runner, pathPtr);
      final Uint8List stylePostcard = readEncodedPostcard(ctx.runner, stylePtr);
      if (pathPostcard.isEmpty || stylePostcard.isEmpty) return -1;
      final List<PathOp> ops = deserializePathOps(pathPostcard);
      final StrokeStyleData style = deserializeStrokeStyle(stylePostcard);
      strokePath(c.image, ops, style);
      return 0;
    } on Object catch (e) {
      ctx.onLog?.call('[aidoku] canvas::stroke: $e');
      return -1;
    }
  },
  'draw_text':
      (
        int ctxRid,
        int textPtr,
        int textLen,
        double size,
        double x,
        double y,
        int font,
        double r,
        double g,
        double b,
        double a,
      ) {
        try {
          final CanvasContextResource? c = ctx.store.get<CanvasContextResource>(ctxRid);
          if (c == null) return -1;
          final int? xi = _finiteInt(x);
          final int? yi = _finiteInt(y);
          final int? cr = _finiteColorChannel(r);
          final int? cg = _finiteColorChannel(g);
          final int? cb = _finiteColorChannel(b);
          final int? ca = _finiteColorChannel(a);
          if (!size.isFinite || xi == null || yi == null || cr == null || cg == null || cb == null || ca == null) {
            return -1;
          }
          final String text = ctx.readString(textPtr, textLen);
          final color = img.ColorRgba8(cr, cg, cb, ca);
          img.drawString(
            c.image,
            text,
            font: img.arial14,
            x: xi,
            y: yi,
            color: color,
          );
          return 0;
        } on Object catch (e) {
          ctx.onLog?.call('[aidoku] canvas::draw_text: $e');
          return -1;
        }
      },
  'get_image': (int ctxRid) {
    try {
      final CanvasContextResource? c = ctx.store.get<CanvasContextResource>(ctxRid);
      if (c == null) return -1;
      return ctx.store.add(ImageResource(c.image.clone()));
    } on Object catch (e) {
      ctx.onLog?.call('[aidoku] canvas::get_image: $e');
      return -1;
    }
  },
  'new_font': (int namePtr, int nameLen) {
    try {
      final String name = ctx.readString(namePtr, nameLen);
      return ctx.store.add(FontResource(name: name, weight: 4));
    } on Object catch (e) {
      ctx.onLog?.call('[aidoku] canvas::new_font: $e');
      return -1;
    }
  },
  'system_font': (int weight) {
    try {
      return ctx.store.add(FontResource(name: 'system', weight: weight));
    } on Object catch (e) {
      ctx.onLog?.call('[aidoku] canvas::system_font: $e');
      return -1;
    }
  },
  'load_font': (int urlPtr, int urlLen) {
    try {
      final String url = ctx.readString(urlPtr, urlLen);
      ctx.onLog?.call(
        '[aidoku] canvas::load_font: font loading not supported (url=$url)',
      );
      return ctx.store.add(FontResource(name: 'loaded', weight: 4));
    } on Object catch (e) {
      ctx.onLog?.call('[aidoku] canvas::load_font: $e');
      return -1;
    }
  },
  'new_image': (int dataPtr, int dataLen) {
    try {
      if (dataLen <= 0 || dataLen > _maxEncodedImageBytes) {
        ctx.onLog?.call('[aidoku] canvas::new_image: invalid byte length ($dataLen)');
        return -1;
      }
      final Uint8List bytes = ctx.runner.readMemory(dataPtr, dataLen);
      final img.Decoder? decoder = img.findDecoderForData(bytes);
      if (decoder == null) return -1;
      final img.DecodeInfo? info = decoder.startDecode(bytes);
      if (info == null || !_isValidCanvasSize(info.width, info.height)) {
        ctx.onLog?.call(
          '[aidoku] canvas::new_image: image dimensions out of bounds '
          '(${info?.width}x${info?.height})',
        );
        return -1;
      }
      final img.Image? decoded = decoder.decodeFrame(0);
      if (decoded == null || !_isValidCanvasSize(decoded.width, decoded.height)) return -1;
      return ctx.store.add(ImageResource(decoded));
    } on Object catch (e) {
      ctx.onLog?.call('[aidoku] canvas::new_image: $e');
      return -1;
    }
  },
  'get_image_data': (int imgRid) {
    try {
      final ImageResource? r = ctx.store.get<ImageResource>(imgRid);
      if (r == null) return -1;
      return ctx.store.addBytes(img.encodePng(r.image));
    } on Object catch (e) {
      ctx.onLog?.call('[aidoku] canvas::get_image_data: $e');
      return -1;
    }
  },
  'get_image_width': (int imgRid) {
    try {
      final ImageResource? r = ctx.store.get<ImageResource>(imgRid);
      if (r == null) return 0.0;
      return r.image.width.toDouble();
    } on Object {
      return 0.0;
    }
  },
  'get_image_height': (int imgRid) {
    try {
      final ImageResource? r = ctx.store.get<ImageResource>(imgRid);
      if (r == null) return 0.0;
      return r.image.height.toDouble();
    } on Object {
      return 0.0;
    }
  },
};
