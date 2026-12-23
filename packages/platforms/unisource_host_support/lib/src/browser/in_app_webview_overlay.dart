import 'package:flutter/foundation.dart' show defaultTargetPlatform;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Hosts a WebView either parked offscreen (preserving DOM/cookies/JS state)
/// or expanded into a modal verification scaffold during visible interaction.
final class SessionOverlayHost extends StatefulWidget {
  const SessionOverlayHost({
    required this.visible,
    required this.onDismiss,
    required this.webView,
    super.key,
  });

  final ValueNotifier<bool> visible;
  final VoidCallback onDismiss;
  final Widget webView;

  @override
  State<SessionOverlayHost> createState() => _SessionOverlayHostState();
}

final class _SessionOverlayHostState extends State<SessionOverlayHost> {
  final GlobalKey _webViewKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final Widget keyedWebView = KeyedSubtree(key: _webViewKey, child: widget.webView);
    return ValueListenableBuilder<bool>(
      valueListenable: widget.visible,
      builder: (BuildContext context, bool shown, Widget? child) {
        if (!shown) {
          return PositionedDirectional(
            start: -20000,
            top: -20000,
            width: 390,
            height: 844,
            child: IgnorePointer(child: child),
          );
        }
        return PositionedDirectional(
          start: 0,
          end: 0,
          top: 0,
          bottom: 0,
          child: Material(
            color: Theme.of(context).colorScheme.surface,
            child: SafeArea(
              child: Column(
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      const SizedBox(width: 16),
                      const Expanded(
                        child: Text(
                          'Browser verification',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      TextButton(
                        onPressed: widget.onDismiss,
                        child: const Text('Close'),
                      ),
                    ],
                  ),
                  Expanded(child: child!),
                ],
              ),
            ),
          ),
        );
      },
      child: keyedWebView,
    );
  }
}

/// Clears persistent WebView storage on iOS/macOS or Android.
Future<void> wipeInAppWebStorage() async {
  if (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.macOS) {
    await WebStorageManager.instance().removeDataModifiedSince(
      dataTypes: WebsiteDataType.ALL,
      date: DateTime.fromMillisecondsSinceEpoch(0),
    );
  } else {
    await WebStorageManager.instance().deleteAllData();
  }
}
