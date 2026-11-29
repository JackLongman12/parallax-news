import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../models/article.dart';
import '../../models/bias.dart';
import '../../models/story.dart';
import '../../services/cover_images.dart';
import '../../services/on_device_ai.dart';
import '../../services/summarizer.dart';
import 'insights.dart';
import '../../state/app_state.dart';
import '../theme.dart';
import '../widgets/common.dart';

class StoryScreen extends StatefulWidget {
  const StoryScreen({super.key, required this.story});
  final Story story;

  @override
  State<StoryScreen> createState() => _StoryScreenState();
}

class _StoryScreenState extends State<StoryScreen> {
  final _watch = Stopwatch()..start();
  double _depth = 0; // how far down the page was read (0..1)
  late final AppState _app;
  late final Future<List<Story>> _related = _app.repo.related(widget.story, _app.profile);
  late final Future<String?> _cover = CoverImages.forStory(widget.story);
  late final StorySummary _summary = Summarizer.summarize(widget.story);


  Story get story => widget.story;

  @override
  void initState() {
    super.initState();
    _app = context.read<AppState>();
    // Find more outlets covering this event, so left/center/right coverage
    // is as complete as possible.
    _app.repo.expandCoverage(widget.story).then((more) {
      if (more.isNotEmpty && mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    // Reading time is one of the strongest interest signals.
    _app.recordDwell(story, _watch.elapsed, depth: _depth);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dist = story.distribution;
    final all = story.uniqueSources;
    List<Article> bySide(Side? side) => all.where((a) => a.source?.bias.side == side).toList();
    // Short labels so every tab fits on screen without swiping.
    final tabs = <(String, List<Article>?)>[
      ('All ${all.length}', all),
      ('Left ${dist.left}', bySide(Side.left)),
      ('Ctr ${dist.center}', bySide(Side.center)),
      ('Right ${dist.right}', bySide(Side.right)),
      if (dist.unrated > 0) ('N/R ${dist.unrated}', bySide(null)),
      ('More', null),
    ];
    final blind = dist.blindspotFor;

    return DefaultTabController(
      length: tabs.length,
      child: Scaffold(
        // One-handed: the main actions sit at the bottom, within thumb reach.
        bottomNavigationBar: _ActionBar(story: story, app: _app),
        body: NotificationListener<ScrollUpdateNotification>(
          onNotification: (n) {
            final m = n.metrics;
            if (m.axis == Axis.vertical && m.maxScrollExtent > 0) {
              final f = (m.pixels / m.maxScrollExtent).clamp(0.0, 1.0);
              if (f > _depth) _depth = f;
            }
            return false;
          },
          child: NestedScrollView(
          headerSliverBuilder: (context, _) => [
            SliverAppBar(
              pinned: true,
              expandedHeight: 230,
              backgroundColor: Brand.black,
              foregroundColor: Colors.white,
              flexibleSpace: FlexibleSpaceBar(background: _hero()),
            ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  // Full headline, never cut off (the photo header has a fixed height).
                  SelectableText(
                    story.title,
                    style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800, height: 1.2, letterSpacing: -0.3),
                  ),
                  const SizedBox(height: 8),
                  Text('${all.length} sources · updated ${timeAgo(story.latest)}', style: theme.textTheme.bodySmall),
                  const SizedBox(height: 10),
                  BiasBar(dist: dist, height: 12, showLabels: true),
                  if (blind != null) ...[
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Brand.purple.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        'Blindspot: few ${blind.label.toLowerCase()}-leaning outlets are covering this story. '
                        'Readers who rely on ${blind.label.toLowerCase()} media may not see it.',
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  AiTldr(story: story, fallback: _summary),
                  const SizedBox(height: 14),
                  CoverageFacts(story: story),
                ]),
              ),
            ),
            SliverPersistentHeader(
              pinned: true,
              delegate: _TabHeader(TabBar(
                isScrollable: false,
                labelPadding: EdgeInsets.zero,
                labelStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                unselectedLabelStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                tabs: [for (final t in tabs) Tab(child: FittedBox(fit: BoxFit.scaleDown, child: Text(t.$1)))],
              )),
            ),
          ],
          body: TabBarView(children: [
            for (final t in tabs)
              if (t.$2 == null)
                _relatedTab()
              else if (t.$2!.isEmpty)
                const EmptyOrError(message: 'No outlets from this side covered the story.')
              else
                ListView.separated(
                  itemCount: t.$2!.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) => ArticleTile(
                    article: t.$2![i],
                    onOpen: () => _app.recordClickThrough(story, t.$2![i]),
                  ),
                ),
          ]),
          ),
        ),
      ),
    );
  }

  /// Cover image with the topic chip; the full headline sits below it.
  Widget _hero() => FutureBuilder<String?>(
        future: _cover,
        initialData: CoverImages.cached(story),
        builder: (context, snap) {
          final img = snap.data;
          return Stack(fit: StackFit.expand, children: [
            const ColoredBox(color: Brand.purple),
            if (img == null) TopicPhoto(story.category, width: decodeWidth(context)),
            if (img != null)
              NetImage(img, width: decodeWidth(context), fallback: TopicPhoto(story.category, width: decodeWidth(context))),
            if (img != null && CoverImages.needsCredit(img))
              Positioned(
                right: 10,
                bottom: 4,
                child: Text('Photo: ${CoverImages.creditFor(img)}', style: const TextStyle(color: Colors.white70, fontSize: 9)),
              ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x66000000), Color(0x11000000), Color(0xD0000000)],
                ),
              ),
            ),
            Positioned(
              left: 18,
              right: 18,
              bottom: 18,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Brand.categoryIcon(story.category), size: 13, color: Colors.white),
                    const SizedBox(width: 4),
                    Text(story.category.label,
                        style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700)),
                  ]),
                ),
              ]),
            ),
          ]);
        },
      );

  Widget _relatedTab() => FutureBuilder<List<Story>>(
        future: _related,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) return const Center(child: CircularProgressIndicator());
          final list = snap.data ?? const [];
          if (list.isEmpty) return const EmptyOrError(message: 'No related stories yet.');
          return ListView.builder(
            padding: const EdgeInsets.only(top: 4, bottom: 24),
            itemCount: list.length,
            itemBuilder: (_, i) => StoryCard(story: list[i]),
          );
        },
      );
}

class _TabHeader extends SliverPersistentHeaderDelegate {
  _TabHeader(this.bar);
  final TabBar bar;

  @override
  double get minExtent => bar.preferredSize.height;
  @override
  double get maxExtent => bar.preferredSize.height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) =>
      Material(color: Theme.of(context).scaffoldBackgroundColor, child: bar);

  @override
  bool shouldRebuild(covariant _TabHeader old) => old.bar != bar;
}

/// TL;DR: extracted (never generated) key points, each attributed to its
/// outlet, plus how each side of the spectrum headlined the story.
class SummaryCard extends StatelessWidget {
  const SummaryCard({super.key, required this.summary, this.ai, this.aiDone = false, this.note});
  final StorySummary summary;

  /// The on-device AI part (summary, progress or button), shown first.
  final Widget? ai;

  /// True when [ai] holds a finished summary: the extracted points are then left out.
  final bool aiDone;

  /// A short line under the summary (why the AI could not run, etc.).
  final String? note;

  @override
  Widget build(BuildContext context) {
    if (summary.isEmpty && ai == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    Widget sourceTag(Article a) {
      final b = a.source?.bias ?? Bias.unrated;
      return Text(' — ${a.sourceName}${b == Bias.unrated ? '' : ' (${b.label})'}',
          style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w700, color: b == Bias.unrated ? null : b.color));
    }

    const sides = [Side.left, Side.center, Side.right, null];
    final framing = [for (final s in sides) if (summary.framing[s] != null) (s, summary.framing[s]!)];
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Brand.purple.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Brand.purple.withValues(alpha: 0.25)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(aiDone ? Icons.auto_awesome_rounded : Icons.notes_rounded, size: 18, color: Brand.purple),
          const SizedBox(width: 6),
          Text('TL;DR', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w900)),
          const Spacer(),
          if (aiDone) Text('AI · on this phone', style: theme.textTheme.labelSmall),
        ]),
        const SizedBox(height: 8),
        if (ai != null) ...[ai!, const SizedBox(height: 8)],
        if (note != null) ...[
          Text(note!, style: theme.textTheme.bodySmall),
          const SizedBox(height: 8),
        ],
        if (!aiDone)
        for (final p in summary.points)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('•  ', style: TextStyle(fontWeight: FontWeight.w900)),
              Expanded(child: Text.rich(TextSpan(children: [TextSpan(text: p.text), WidgetSpan(child: sourceTag(p.article))]))),
            ]),
          ),
        if (framing.length >= 2) ...[
          if (aiDone || summary.points.isNotEmpty) const Divider(),
          Text('How each side headlined it', style: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w800)),
          const SizedBox(height: 6),
          for (final f in framing)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Container(
                  width: 52,
                  margin: const EdgeInsets.only(right: 8, top: 2),
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: (f.$1?.color ?? Bias.unrated.color).withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(f.$1?.label ?? 'N/R',
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: f.$1?.color)),
                ),
                Expanded(child: Text.rich(TextSpan(children: [TextSpan(text: f.$2.title), WidgetSpan(child: sourceTag(f.$2))]))),
              ]),
            ),
        ],
        const SizedBox(height: 4),
        Text(
            aiDone
                ? 'Written by Gemini Nano on your phone from ${summary.outlets} outlets\' own text. Nothing is sent '
                    'away. It can still get details wrong, so check the coverage below.'
                : 'Auto-extracted from ${summary.outlets} outlets — quotes their own words, never rewritten. '
                    'Read the full coverage below for every detail.',
            style: theme.textTheme.bodySmall?.copyWith(fontStyle: FontStyle.italic)),
      ]),
    );
  }
}

/// The story's one TL;DR card: a detailed Gemini Nano summary written on this
/// phone, or the extracted key points when the AI can't run.
class AiTldr extends StatefulWidget {
  const AiTldr({super.key, required this.story, required this.fallback});
  final Story story;
  final StorySummary fallback;

  @override
  State<AiTldr> createState() => _AiTldrState();
}

class _AiTldrState extends State<AiTldr> {
  static const _minChars = 300; // below this there is nothing to summarise
  static const _perArticle = 700; // keeps one long article from crowding out the rest
  static const _maxInput = 7500; // leaves room for a long answer in Nano's ~4000-token window
  bool _busy = false;
  String? _text;
  String? _note;
  late Future<AiStatus> _status = OnDeviceAi.status();

  String get _key => '${widget.story.id}:${widget.story.articles.length}';

  @override
  void initState() {
    super.initState();
    _text = OnDeviceAi.cached(_key);
    // Write it straight away when the model is ready; no tap needed.
    _status.then((s) {
      if (mounted && s == AiStatus.available && _text == null && !_busy && _input().length >= _minChars) _run();
    });
  }

  /// One line per outlet: name, lean, headline and its description. Rated and
  /// more detailed articles first, so the best material fits the window.
  String _input() {
    final seen = <String>{};
    final arts = [
      for (final a in widget.story.articles)
        if (seen.add(a.title.toLowerCase().trim())) a
    ]..sort((a, b) => b.snippet.length.compareTo(a.snippet.length));
    final buf = StringBuffer();
    for (final a in arts) {
      final bias = a.source?.bias ?? Bias.unrated;
      final lean = bias == Bias.unrated ? '' : ', ${bias.label}';
      var body = a.snippet.trim();
      if (body.length > _perArticle) body = '${body.substring(0, _perArticle)}…';
      final line = '[${a.sourceName}$lean] ${a.title}${body.isEmpty ? '' : ' — $body'}\n';
      if (buf.length + line.length > _maxInput) break;
      buf.write(line);
    }
    return buf.toString().trim();
  }

  static const _prompt = 'You are writing a detailed news briefing for a reader who wants the full picture, '
      'not a one-liner. Use ONLY facts stated in the coverage below.\n\n'
      'Write:\n'
      'Overview: 2 to 3 sentences on what happened, who is involved, and why it matters.\n'
      'Then 5 to 7 bullet points. Start each with "- ". Each bullet is one or two complete sentences with '
      'concrete specifics: names, roles, places, dates, numbers, amounts, what people said, the background '
      'that led here, and what happens next.\n'
      'If outlets disagree or stress different things, end with a bullet that starts with '
      '"- Coverage differs:" and say how, naming the outlets.\n'
      'Do not invent facts, add opinions, use markdown bold, or write a title.\n\n'
      'Coverage (one line per outlet, with its political lean where known):\n';

  Future<void> _run() async {
    final text = _input();
    if (text.length < _minChars) {
      setState(() => _note = 'Not enough coverage text yet for an AI summary.');
      return;
    }
    setState(() {
      _busy = true;
      _note = null;
    });
    final out = await OnDeviceAi.summarize(text, prompt: _prompt, key: _key);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _text = out;
      _note = out == null ? 'AI summary failed: ${OnDeviceAi.detail ?? 'unknown error'}' : null;
      if (out == null) _status = OnDeviceAi.status();
    });
  }

  Widget _rendered(ThemeData theme) {
    final children = <Widget>[];
    for (var line in _text!.split('\n')) {
      line = line.replaceAll('**', '').trim();
      if (line.isEmpty) continue;
      final bullet = RegExp(r'^[-•*]\s+').hasMatch(line);
      if (bullet) {
        line = line.replaceFirst(RegExp(r'^[-•*]\s+'), '');
        final differs = line.toLowerCase().startsWith('coverage differs:');
        children.add(Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('•  ', style: TextStyle(fontWeight: FontWeight.w900, color: differs ? Brand.purple : null)),
            Expanded(
              child: differs
                  ? Text.rich(TextSpan(children: [
                      const TextSpan(text: 'Coverage differs: ', style: TextStyle(fontWeight: FontWeight.w800)),
                      TextSpan(text: line.substring('coverage differs:'.length).trim()),
                    ]))
                  : Text(line, style: const TextStyle(height: 1.35)),
            ),
          ]),
        ));
      } else {
        line = line.replaceFirst(RegExp(r'^overview:\s*', caseSensitive: false), '');
        children.add(Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Text(line, style: theme.textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w600, height: 1.35)),
        ));
      }
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: children);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return FutureBuilder<AiStatus>(
      future: _status,
      builder: (context, snap) {
        final status = snap.data;
        final android = OnDeviceAi.supportedPlatform;
        Widget? ai;
        String? note = _note;
        if (_text != null) {
          ai = _rendered(theme);
        } else if (_busy) {
          ai = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Writing a detailed summary on your phone…', style: theme.textTheme.bodySmall),
            const SizedBox(height: 6),
            const LinearProgressIndicator(minHeight: 3),
          ]);
        } else if (android && (status == AiStatus.downloadable || status == AiStatus.downloading ||
            (status == AiStatus.available && _note != null))) {
          final downloading = status == AiStatus.downloading;
          ai = Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: downloading ? null : _run,
              icon: const Icon(Icons.auto_awesome_rounded, size: 18),
              label: Text(downloading
                  ? 'AI model downloading…'
                  : status == AiStatus.downloadable
                      ? 'Download the AI model and summarise'
                      : 'Try the AI summary again'),
            ),
          );
        } else if (android && status == AiStatus.unavailable && note == null) {
          note = 'AI summary not available on this phone (${OnDeviceAi.detail ?? 'Gemini Nano is not set up'}). '
              'Showing key points from the coverage instead.';
        }
        return SummaryCard(summary: widget.fallback, ai: ai, aiDone: _text != null, note: note);
      },
    );
  }
}

/// Bottom action bar for the story page (reachable with one thumb).
class _ActionBar extends StatelessWidget {
  const _ActionBar({required this.story, required this.app});
  final Story story;
  final AppState app;

  void _toast(BuildContext context, String msg) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 2)));

  @override
  Widget build(BuildContext context) {
    final surface = Theme.of(context).colorScheme.surface;
    return SafeArea(
      minimum: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      child: Container(
        height: 60,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: Color.alphaBlend(Brand.purple.withValues(alpha: 0.10), surface),
          borderRadius: BorderRadius.circular(30),
        ),
        child: Row(children: [
          IconButton(
            tooltip: 'More like this',
            icon: const Icon(Icons.thumb_up_alt_outlined),
            onPressed: () {
              HapticFeedback.selectionClick();
              app.moreLikeThis(story);
              _toast(context, 'Got it: more stories like this');
            },
          ),
          IconButton(
            tooltip: 'Less like this',
            icon: const Icon(Icons.thumb_down_alt_outlined),
            onPressed: () {
              HapticFeedback.selectionClick();
              app.lessLikeThis(story);
              _toast(context, 'Got it: fewer stories like this');
            },
          ),
          IconButton(
            tooltip: 'Share',
            icon: const Icon(Icons.ios_share_rounded),
            onPressed: () {
              app.recordShare(story);
              SharePlus.instance.share(ShareParams(text: '${story.title}\n${story.lead.url}\n\nCompare coverage on Parallax News'));
            },
          ),
          const Spacer(),
          FilledButton.icon(
            icon: const Icon(Icons.open_in_new_rounded, size: 18),
            label: const Text('Read original'),
            onPressed: () {
              app.recordClickThrough(story, story.lead);
              openArticle(context, story.lead.url);
            },
          ),
          const SizedBox(width: 4),
        ]),
      ),
    );
  }
}
