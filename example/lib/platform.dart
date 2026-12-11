import 'package:flutter/foundation.dart';

bool get nativeAndroid =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
bool get nativeIos => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
bool get nativeApple =>
    nativeIos || (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS);
bool get nativeLinux =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;
bool get hasPeripheralTools =>
    nativeAndroid || nativeApple || nativeLinux || nativeWindows;
bool get hasL2capTools => nativeAndroid || nativeApple || nativeLinux;

bool get nativeWindows =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
bool get hasWriteLimit => nativeAndroid || nativeApple || nativeWindows;
bool get hasConnectedRssi => nativeAndroid || nativeApple;
