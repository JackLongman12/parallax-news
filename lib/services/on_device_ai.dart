import 'dart:io';

import 'package:flutter/services.dart';

/// Whether this phone can write summaries on-device (Gemini Nano via AICore).
enum AiStatus { available, downloadable, downloading, unavailable }

/// Talks to the native side (android/.../GenAiBridge.kt). Every call fails
/// soft: on iOS, desktop, tests, or a phone without Gemini Nano the feature
/// reports [AiStatus.unavailable], with the reason in [detail].
class OnDeviceAi {
  static const _channel = MethodChannel('parallax/genai');
  static bool _ready = false;

  /// Summaries already written this session, by story (and its size, so a
  /// story that gained outlets gets a fresh summary).
  static final Map<String, String> _cache = {};
  static String? cached(String key) => _cache[key];

  /// Why the last check did not return "available" (shown to the user).
  static String? detail;

  static bool get supportedPlatform => Platform.isAndroid;

  /// What the user can do about [detail], based on AICore's documented error codes.
  static String get advice {
    final d = (detail ?? '').toLowerCase();
    if (d.contains('606') || d.contains('feature_not_found')) {
      return 'AICore has not finished downloading its setup yet. Leave the phone on Wi-Fi and charging '
          'for a few hours, then check again.';
    }
    if (d.contains('601') || d.contains('binding')) {
      return 'Parallax could not connect to AICore. Update AICore in the Play Store, then uninstall '
          'and reinstall Parallax.';
    }
    if (d.contains('bootloader')) return 'Gemini Nano does not run on phones with an unlocked bootloader.';
    if (d.contains('host') || d.contains('download_error')) {
      return 'AICore could not reach Google to download the model. Check your connection and try again.';
    }
    if (d.contains('background')) return 'Keep Parallax open on screen while it summarises.';
    return 'Update AICore in the Play Store, keep the phone on Wi-Fi for a while, then check again.';
  }

  /// Asks the phone each time until it says "available", so a finished
  /// download or an AICore update shows up without restarting the app.
  static Future<AiStatus> status() async {
    if (_ready) return AiStatus.available;
    try {
      final s = await _channel.invokeMethod<String>('status') ?? '';
      final parts = s.split(':');
      detail = parts.length > 1 ? parts.sublist(1).join(':').trim() : null;
      final st = switch (parts.first) {
        'available' => AiStatus.available,
        'downloadable' => AiStatus.downloadable,
        'downloading' => AiStatus.downloading,
        _ => AiStatus.unavailable,
      };
      _ready = st == AiStatus.available;
      return st;
    } on MissingPluginException {
      detail = 'This build has no on-device AI bridge.';
      return AiStatus.unavailable;
    } catch (e) {
      detail = '$e';
      return AiStatus.unavailable;
    }
  }

  /// Runs [prompt] followed by [text] on Gemini Nano and returns its reply,
  /// or null if it could not run (the reason is then in [detail]).
  static Future<String?> summarize(String text, {required String prompt, String? key}) async {
    if (key != null && _cache[key] != null) return _cache[key];
    try {
      final out = (await _channel.invokeMethod<String>('summarize', {'text': text, 'prompt': prompt}))?.trim();
      if (out == null || out.isEmpty) {
        detail = 'The model returned no text.';
        return null;
      }
      _ready = true;
      if (key != null) {
        if (_cache.length > 100) _cache.clear();
        _cache[key] = out;
      }
      return out;
    } on PlatformException catch (e) {
      detail = e.code == 'downloading' ? 'The model is still downloading. Try again in a few minutes.' : (e.message ?? e.code);
      return null;
    } catch (e) {
      detail = '$e';
      return null;
    }
  }

  static const _months = [
    'january', 'february', 'march', 'april', 'may', 'june', 'july', 'august',
    'september', 'october', 'november', 'december',
  ];
  static const _common = {
    'The', 'This', 'That', 'These', 'Those', 'It', 'Its', 'He', 'She', 'They', 'Their', 'His', 'Her', 'We',
    'In', 'On', 'At', 'As', 'An', 'A', 'And', 'But', 'Or', 'For', 'From', 'With', 'After', 'Before', 'While',
    'Coverage', 'Overview', 'Some', 'Other', 'Others', 'Several', 'Many', 'Most', 'Both', 'Meanwhile',
    'However', 'Also', 'According', 'If', 'When', 'Where', 'Which', 'Who', 'What', 'Why', 'How', 'There',
    'Left', 'Right', 'Center', 'Centre', 'Lean', 'Outlets', 'Reports', 'Report', 'News',
  };

  /// Small on-device models sometimes fill gaps from memory (wrong dates,
  /// numbers, names). Keeps only sentences whose numbers, months and names all
  /// appear in [source]; returns the cleaned text and how many were removed.
  static (String, int) ground(String out, String source) {
    final src = source.toLowerCase().replaceAll(',', '');
    final srcWords = RegExp(r"[a-z][a-z'’\-]+").allMatches(src).map((m) => m.group(0)!).toSet();
    bool supported(String sentence) {
      final low = sentence.toLowerCase();
      for (final m in RegExp(r'\d[\d,.]*').allMatches(low)) {
        var n = m.group(0)!.replaceAll(',', '');
        n = n.replaceFirst(RegExp(r'\.+$'), '');
        if (n.isNotEmpty && !src.contains(n)) return false;
      }
      for (final month in _months) {
        if (RegExp('\\b$month\\b').hasMatch(low) && !src.contains(month)) return false;
      }
      var unknownNames = 0;
      final words = RegExp(r"[A-Za-z][A-Za-z'’\-]*").allMatches(sentence).map((m) => m.group(0)!).toList();
      for (var i = 1; i < words.length; i++) {
        final w = words[i];
        if (w.length < 3 || w[0] != w[0].toUpperCase() || w[0] == w[0].toLowerCase() || _common.contains(w)) continue;
        final lw = w.toLowerCase().replaceFirst(RegExp(r"['’]s$"), '');
        if (!srcWords.contains(lw) && !src.contains(lw)) unknownNames++;
      }
      return unknownNames < 2;
    }

    var removed = 0;
    final lines = <String>[];
    for (final line in out.split('\n')) {
      final t = line.trim();
      if (t.isEmpty) continue;
      final prefix = RegExp(r'^([-•*]\s+|overview:\s*)', caseSensitive: false).firstMatch(t)?.group(0) ?? '';
      final body = t.substring(prefix.length);
      final sentences = body.split(RegExp(r'(?<=[.!?])\s+(?=[A-Z"“‘(])'));
      final kept = <String>[];
      for (final sn in sentences) {
        if (sn.trim().isEmpty) continue;
        if (supported(sn)) {
          kept.add(sn.trim());
        } else {
          removed++;
        }
      }
      // A "Coverage differs:" line that lost its content is dropped whole.
      if (kept.isEmpty || (kept.length == 1 && kept.first.toLowerCase() == 'coverage differs:')) continue;
      lines.add('$prefix${kept.join(' ')}');
    }
    return (lines.join('\n'), removed);
  }
}
