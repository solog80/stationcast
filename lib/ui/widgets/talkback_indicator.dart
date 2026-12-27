import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../return_feed/return_feed_controller.dart';
import '../../return_feed/return_feed_player.dart';
import '../../talkback/talkback_controller.dart';
import '../../theme/control_room_theme.dart';

class TalkbackIndicator extends ConsumerWidget {
  const TalkbackIndicator({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final talkback = ref.watch(talkbackControllerProvider);
    final feed = ref.watch(returnFeedControllerProvider);
    // Return-feed audio and talkback share one WHEP audio track. The indicator
    // must therefore be off whenever that track is muted or not playing.
    final active =
        talkback.active &&
        feed.playback == ReturnFeedState.playing &&
        !feed.muted;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.mic,
            size: 10,
            color: active ? ControlRoomColors.amber : Colors.white38,
          ),
          const SizedBox(width: 4),
          Text(
            active ? 'TALK' : 'TALK OFF',
            style: TextStyle(
              color: active ? ControlRoomColors.amber : Colors.white38,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}
