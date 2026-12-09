import 'package:saf/saf.dart';

/// One Saf instance for the entire app. Creating a new Saf() per store
/// causes the plugin's native binding to lose the current tree grant on
/// some Android versions, which manifests as intermittent permission
/// failures after the first operation.
final Saf globalSaf = Saf();