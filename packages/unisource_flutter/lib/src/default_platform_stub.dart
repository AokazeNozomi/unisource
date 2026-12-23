import 'package:unisource_web/unisource_web.dart';

/// Registers the default web implementation when no registrant has run yet.
void registerDefaultUnisourcePlatform() {
  UnisourceWeb.registerWith();
}
