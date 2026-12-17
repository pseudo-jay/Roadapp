import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/hazard.dart';
import '../services/hazard_alert_engine.dart';
import '../services/hazard_alert_service.dart';
import 'common.dart';

/// Top-of-screen "hazard ahead" alert, or the "still there?" question after
/// passing one. Big, high-contrast and glanceable; spoken aloud as well.
class HazardAlertBanner extends StatelessWidget {
  const HazardAlertBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final alerts = context.watch<HazardAlertService>();
    final current = alerts.current;
    final question = alerts.question;

    Widget child = const SizedBox(width: double.infinity);
    if (current != null) {
      child = _AheadCard(
        key: ValueKey('a${current.report.id}'),
        ahead: current,
      );
    } else if (question != null) {
      child = _QuestionCard(
        key: ValueKey('q${question.id}'),
        hazard: question.hazard,
        onAnswer: alerts.answer,
      );
    }

    return AnimatedSize(
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 250),
        transitionBuilder: (c, a) => SizeTransition(
          sizeFactor: a,
          alignment: Alignment.topCenter,
          child: FadeTransition(opacity: a, child: c),
        ),
        child: child,
      ),
    );
  }
}

class _AheadCard extends StatelessWidget {
  const _AheadCard({super.key, required this.ahead});
  final HazardAhead ahead;

  @override
  Widget build(BuildContext context) {
    final r = ahead.report;
    final h = r.hazard;
    final lane = switch (r.blockage) {
      Blockage.unknown => null,
      Blockage.shoulder => 'On the shoulder',
      _ => r.blockage.label,
    };
    final crowd = [
      'Reported ${timeAgo(r.submittedAt ?? r.createdAt).toLowerCase()}',
      if (r.confirmations > 0)
        '${r.confirmations} confirmation${r.confirmations == 1 ? '' : 's'}',
    ].join(' · ');

    return Semantics(
      liveRegion: true,
      label: ahead.spoken,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        child: Material(
          color: const Color(0xFFB91C1C),
          borderRadius: BorderRadius.circular(20),
          elevation: 6,
          shadowColor: Colors.black38,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
            child: Row(
              children: [
                Container(
                  width: 54,
                  height: 54,
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(h.icon, color: h.color, size: 30),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${ahead.title} ahead',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.3,
                        ),
                      ),
                      Text(
                        [
                          HazardAlertEngine.describeDistance(
                            ahead.distanceMeters,
                          ),
                          ?lane,
                        ].join(' · '),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        crowd,
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.85),
                          fontSize: 12.5,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Dismiss',
                  color: Colors.white,
                  onPressed: context.read<HazardAlertService>().dismissCurrent,
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _QuestionCard extends StatelessWidget {
  const _QuestionCard({
    super.key,
    required this.hazard,
    required this.onAnswer,
  });

  final HazardType hazard;
  final Future<void> Function(bool?) onAnswer;

  @override
  Widget build(BuildContext context) {
    Widget button(String label, IconData icon, bool value) => Expanded(
      child: FilledButton.icon(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 52),
          backgroundColor: Colors.white,
          foregroundColor: const Color(0xFF0F172A),
        ),
        onPressed: () => onAnswer(value),
        icon: Icon(icon),
        label: Text(label),
      ),
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Material(
        color: const Color(0xFF1E293B),
        borderRadius: BorderRadius.circular(20),
        elevation: 6,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(hazard.icon, color: Colors.white),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Was the ${hazard.spoken} still there?',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Skip',
                    color: Colors.white70,
                    onPressed: () => onAnswer(null),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const Text(
                'Just say “yes” or “no” — your answer helps the next driver.',
                style: TextStyle(color: Colors.white70),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  button('Still there', Icons.check_rounded, true),
                  const SizedBox(width: 10),
                  button('Gone', Icons.remove_done_rounded, false),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
