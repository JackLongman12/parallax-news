import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import '../models/bias.dart';
import '../models/story.dart';
import 'on_device_ai.dart';

/// A finished on-device summary of a story.
class AiSummary {
  AiSummary(this.text, this.removed, this.outlets);
  final String text;

  /// Sentences dropped because the coverage did not back them up.
  final int removed;

  /// How many outlets' text the summary was built from.
  final int outlets;
}

/// Builds detailed, grounded story summaries with Gemini Nano.
///
/// Nano reads about 4,000 tokens at a time, so a story with many outlets is
/// read in batches: each batch is turned into a list of facts, then the
/// summary is written from all the facts together. Every sentence of the
/// result is checked against the outlets' own text ([OnDeviceAi.ground]).
///
/// Android only lets Nano run while the app is on screen, so [prefetch] writes
/// summaries for the feed's top stories while the app is open and saves them
/// on the phone; opening a story then shows its summary immediately.
class AiBriefing {
  static const minChars = 300; // below this there is nothing to summarise
  static const _perArticle = 700; // keeps one long article from crowding out the rest
  static const _batch = 6000; // characters of coverage per Nano call
  static const _maxBatches = 6; // ~36k characters; enough for 80+ outlets' descriptions
  static const _prefetchLimit = 12; // stories per session (AICore has a battery quota)

  static String key(Story s) => '${s.id}:${s.articles.length}';

  /// One line per outlet: name, lean, headline and its description. Most
  /// detailed first, duplicate headlines removed.
  static List<String> lines(Story s) {
    final seen = <String>{};
    final arts = [
      for (final a in s.articles)
        if (seen.add(a.title.toLowerCase().trim())) a
    ]..sort((a, b) => b.snippet.length.compareTo(a.snippet.length));
    return [
      for (final a in arts)
        () {
          final bias = a.source?.bias ?? Bias.unrated;
          final lean = bias == Bias.unrated ? '' : ', ${bias.label}';
          var body = a.snippet.trim();
          if (body.length > _perArticle) body = '${body.substring(0, _perArticle)}…';
          return '[${a.sourceName}$lean] ${a.title}${body.isEmpty ? '' : ' — $body'}';
        }()
    ];
  }

  static bool enoughText(Story s) => lines(s).join('\n').length >= minChars;

  static const _rules = 'Use ONLY facts written in the text below. Do NOT use anything you remember about '
      'these people, companies or events, because it may be out of date or wrong. Only include a date, '
      'year, number, amount or name if it appears word-for-word in the text. If you are not sure a detail '
      'is in the text, leave it out.\n\n';

  static const _factsPrompt = 'List the concrete facts in the news coverage below, one per line, each '
      'starting with "- ". Include names, roles, places, dates, numbers, amounts, what people said and what '
      'happens next, and put the outlet that reported it in brackets at the end, like (Reuters). '
      'Copy details exactly. $_rules'
      'Coverage (one line per outlet, with its political lean where known):\n';

  static const _summaryPrompt = 'You are writing a detailed news briefing for a reader who wants the full '
      'picture. $_rules'
      'Write:\n'
      'Overview: 2 to 3 sentences on what happened, who is involved, and why it matters.\n'
      'Then up to 7 bullet points, starting each with "- ". Each is one or two complete sentences with the '
      'concrete specifics the text gives: names, roles, places, dates, numbers, what people said, and what '
      'happens next. Write fewer bullets if the text has fewer facts; never pad.\n'
      'If outlets disagree or stress different things, end with a bullet that starts with '
      '"- Coverage differs:" and say how, naming the outlets.\n'
      'No markdown bold, no title, no opinions.\n\n';

  // ---------------- cache (memory + a small file on the phone) ----------------

  static final Map<String, String> _mem = {};
  static bool _loaded = false;
  static File? _file;

  static Future<void> _load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      _file = File('${(await getApplicationSupportDirectory()).path}/ai_summaries.json');
      if (await _file!.exists()) {
        final m = jsonDecode(await _file!.readAsString());
        if (m is Map) m.forEach((k, v) => _mem[k.toString()] = v.toString());
      }
    } catch (_) {}
  }

  static Future<void> _save(String key, String text) async {
    _mem.remove(key);
    _mem[key] = text; // newest last
    while (_mem.length > 300) {
      _mem.remove(_mem.keys.first);
    }
    try {
      await _file?.writeAsString(jsonEncode(_mem));
    } catch (_) {}
  }

  static AiSummary? _finish(Story s, String raw) {
    final all = lines(s);
    final (clean, removed) = OnDeviceAi.ground(raw, all.join('\n'));
    if (clean.trim().isEmpty) return null;
    return AiSummary(clean, removed, all.length);
  }

  /// A saved summary for this story, if one was already written.
  static Future<AiSummary?> cached(Story s) async {
    await _load();
    final raw = _mem[key(s)];
    return raw == null ? null : _finish(s, raw);
  }

  static final Map<String, Future<AiSummary?>> _inFlight = {};

  /// Writes (or returns the saved) summary. [progress] gets (done, total) Nano calls.
  /// Returns null if Nano could not run; the reason is in [OnDeviceAi.detail].
  static Future<AiSummary?> build(Story s, {void Function(int done, int total)? progress}) {
    final k = key(s);
    return _inFlight[k] ??= _build(s, progress).whenComplete(() => _inFlight.remove(k));
  }

  static Future<AiSummary?> _build(Story s, void Function(int, int)? progress) async {
    final have = await cached(s);
    if (have != null) return have;
    final all = lines(s);
    final text = all.join('\n');
    if (text.length < minChars) return null;

    String? raw;
    if (text.length <= _batch) {
      progress?.call(0, 1);
      raw = await OnDeviceAi.summarize(text, prompt: _summaryPrompt + 'Coverage (one line per outlet, with its political lean where known):\n');
    } else {
      // Read every outlet in batches, then summarise the collected facts.
      final batches = <String>[];
      var cur = StringBuffer();
      for (final l in all) {
        if (cur.length + l.length + 1 > _batch && cur.isNotEmpty) {
          batches.add(cur.toString());
          cur = StringBuffer();
          if (batches.length == _maxBatches) break;
        }
        cur.writeln(l);
      }
      if (cur.isNotEmpty && batches.length < _maxBatches) batches.add(cur.toString());
      final total = batches.length + 1;
      final facts = StringBuffer();
      for (var i = 0; i < batches.length; i++) {
        progress?.call(i, total);
        final f = await OnDeviceAi.summarize(batches[i], prompt: _factsPrompt);
        if (f == null) {
          if (facts.isEmpty) return null; // Nano can't run at all
          continue;
        }
        // Keep only facts the batch itself supports, before they are combined.
        facts.writeln(OnDeviceAi.ground(f, batches[i]).$1);
      }
      progress?.call(batches.length, total);
      var joined = facts.toString().trim();
      if (joined.length > _batch) joined = joined.substring(0, _batch);
      if (joined.isEmpty) return null;
      raw = await OnDeviceAi.summarize(joined,
          prompt: '${_summaryPrompt}Facts collected from ${all.length} outlets (the reporting outlet is in brackets):\n');
    }
    if (raw == null) return null;
    await _save(key(s), raw);
    return _finish(s, raw);
  }

  // ---------------- writing ahead for the feed ----------------

  static List<Story> _queue = [];
  static bool _running = false;
  static int _doneThisSession = 0;

  /// Writes summaries for [stories] (in order) one at a time while the app is
  /// on screen. A newer call replaces the queue. Stops quietly if Nano can't run.
  static void prefetch(List<Story> stories) {
    if (!OnDeviceAi.supportedPlatform) return;
    _queue = [for (final s in stories.take(20)) if (enoughText(s)) s];
    if (!_running) unawaited(_drain());
  }

  static Future<void> _drain() async {
    _running = true;
    try {
      if (await OnDeviceAi.status() != AiStatus.available) return;
      await _load();
      while (_queue.isNotEmpty && _doneThisSession < _prefetchLimit) {
        // Nano is blocked in the background; wait until the app is back on screen.
        if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
          await Future<void>.delayed(const Duration(seconds: 5));
          continue;
        }
        final s = _queue.removeAt(0);
        if (_mem.containsKey(key(s))) continue;
        final r = await build(s);
        if (r == null && OnDeviceAi.detail != null && !(OnDeviceAi.detail!.contains('BUSY'))) return;
        _doneThisSession++;
        await Future<void>.delayed(const Duration(seconds: 2)); // gentle on battery / AICore quota
      }
    } catch (_) {
      // Writing ahead is best-effort.
    } finally {
      _running = false;
    }
  }
}
