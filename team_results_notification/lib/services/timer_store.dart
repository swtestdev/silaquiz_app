import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Kind of active countdown window.
enum TimerSessionKind {
  question,
  roundFinal,
}

/// Server-authoritative timer window anchored on [endsAtUtc].
class TimerSession {
  const TimerSession({
    required this.eventId,
    required this.kind,
    required this.roundName,
    required this.startedAtUtc,
    required this.endsAtUtc,
    required this.totalSeconds,
    this.questionId = 0,
  });

  final String eventId;
  final TimerSessionKind kind;
  final String roundName;
  final DateTime startedAtUtc;
  final DateTime endsAtUtc;
  final int totalSeconds;
  final int questionId;

  bool isActiveAt(DateTime nowUtc) => endsAtUtc.isAfter(nowUtc);

  int remainingSecondsAt(DateTime nowUtc) {
    final sec = endsAtUtc.difference(nowUtc).inSeconds;
    return sec < 0 ? 0 : sec;
  }

  /// UI countdown: never above [totalSeconds]; full total until [startedAtUtc].
  int displayRemainingSecondsAt(DateTime nowUtc) {
    final raw = remainingSecondsAt(nowUtc);
    if (totalSeconds <= 0) return raw < 0 ? 0 : raw;
    if (nowUtc.isBefore(startedAtUtc)) return totalSeconds;
    return raw.clamp(0, totalSeconds);
  }

  Map<String, dynamic> toJson() => {
        'event_id': eventId,
        'kind': kind.name,
        'round_name': roundName,
        'started_at_utc': startedAtUtc.toIso8601String(),
        'ends_at_utc': endsAtUtc.toIso8601String(),
        'total_seconds': totalSeconds,
        'question_id': questionId,
      };

  static TimerSession? fromJson(Map<String, dynamic>? json) {
    if (json == null) return null;
    try {
      final kindName = json['kind'] as String? ?? '';
      final kind = TimerSessionKind.values.firstWhere(
        (k) => k.name == kindName,
        orElse: () => TimerSessionKind.question,
      );
      final started = TimerStore.parseUtc(json['started_at_utc'] as String?);
      final ends = TimerStore.parseUtc(json['ends_at_utc'] as String?);
      if (started == null || ends == null) return null;
      return TimerSession(
        eventId: json['event_id']?.toString() ?? '',
        kind: kind,
        roundName: json['round_name']?.toString() ?? '',
        startedAtUtc: started,
        endsAtUtc: ends,
        totalSeconds: TimerStore.parseInt(json['total_seconds']),
        questionId: TimerStore.parseInt(json['question_id']),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Snapshot for progress bar / numeric display.
class TimerDisplayState {
  const TimerDisplayState({
    required this.activeTimer,
    required this.remainingSeconds,
    required this.totalSeconds,
    required this.isRunning,
    required this.startTimerStatus,
    required this.lastTimerStatus,
  });

  final String activeTimer;
  final int remainingSeconds;
  final int totalSeconds;
  final bool isRunning;
  final String startTimerStatus;
  final String lastTimerStatus;

  static const idle = TimerDisplayState(
    activeTimer: 'Idle',
    remainingSeconds: 0,
    totalSeconds: 0,
    isRunning: false,
    startTimerStatus: 'Idle',
    lastTimerStatus: 'Idle',
  );
}

/// Single source of truth for question + round-final countdowns (Option A).
class TimerStore {
  TimerStore._();

  static final TimerStore instance = TimerStore._();

  static const _prefsQuestionKey = 'timer_store_question_session';
  static const _prefsRoundFinalKey = 'timer_store_round_final_session';

  TimerSession? _questionSession;
  TimerSession? _roundFinalSession;
  Timer? _ticker;
  Duration _serverUtcOffset = Duration.zero;
  final List<VoidCallback> _listeners = [];

  /// Estimated server UTC minus local UTC (from echo `server_time_utc`).
  void updateServerClockOffset(String? serverTimeIso) {
    final server = parseUtc(serverTimeIso);
    if (server == null) return;
    _serverUtcOffset = server.difference(DateTime.now().toUtc());
  }

  @visibleForTesting
  Duration get serverUtcOffsetForTest => _serverUtcOffset;

  DateTime get _nowUtcForTimer => DateTime.now().toUtc().add(_serverUtcOffset);

  TimerSession? get questionSession => _questionSession;
  TimerSession? get roundFinalSession => _roundFinalSession;

  /// Question id for the active per-question countdown, when known.
  int get activeQuestionId {
    final now = _nowUtcForTimer;
    final q = _questionSession;
    if (q != null && q.isActiveAt(now) && q.questionId > 0) {
      return q.questionId;
    }
    return 0;
  }

  static int parseInt(dynamic v) {
    if (v == null) return 0;
    if (v is int) return v;
    if (v is num) return v.round();
    return int.tryParse(v.toString()) ?? 0;
  }

  static DateTime? parseUtc(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      var dt = DateTime.parse(raw);
      if (!raw.endsWith('Z') &&
          !raw.contains('+') &&
          !raw.contains('-', 10)) {
        dt = DateTime.utc(
          dt.year,
          dt.month,
          dt.day,
          dt.hour,
          dt.minute,
          dt.second,
          dt.millisecond,
          dt.microsecond,
        );
      } else {
        dt = dt.toUtc();
      }
      return dt;
    } catch (_) {
      return null;
    }
  }

  static bool roundNameKeysMatch(String a, String b) {
    final x = a.trim().toLowerCase();
    final y = b.trim().toLowerCase();
    return x.isNotEmpty && y.isNotEmpty && x == y;
  }

  void addListener(VoidCallback listener) {
    if (!_listeners.contains(listener)) {
      _listeners.add(listener);
    }
  }

  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
  }

  void _notify() {
    for (final l in List<VoidCallback>.from(_listeners)) {
      l();
    }
  }

  void _ensureTicker() {
    if (_ticker != null) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_onTick());
    });
  }

  void _stopTickerIfIdle() {
    final now = _nowUtcForTimer;
    final qActive = _questionSession?.isActiveAt(now) ?? false;
    final rActive = _roundFinalSession?.isActiveAt(now) ?? false;
    if (!qActive && !rActive) {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  Future<void> _onTick() async {
    final changed = await _expireSessionsIfNeeded();
    if (changed) {
      await _persistSessions();
      await _syncLegacyPrefs();
      _notify();
    } else {
      _notify();
    }
    _stopTickerIfIdle();
  }

  Future<bool> _expireSessionsIfNeeded() async {
    final now = _nowUtcForTimer;
    var changed = false;
    if (_questionSession != null && !_questionSession!.isActiveAt(now)) {
      _questionSession = null;
      changed = true;
    }
    if (_roundFinalSession != null && !_roundFinalSession!.isActiveAt(now)) {
      final rn = _roundFinalSession!.roundName;
      final prefs = await SharedPreferences.getInstance();
      final lastWasRunning =
          (prefs.getString('last_timer_status') ?? '') == 'Running';
      _roundFinalSession = null;
      changed = true;
      if (lastWasRunning && rn.isNotEmpty) {
        await _addRoundFinalTimerExpired(prefs, rn);
      }
    }
    return changed;
  }

  /// Progress bar: round final wins over per-question START.
  TimerDisplayState get displayState {
    final now = _nowUtcForTimer;
    final q = _questionSession;
    final r = _roundFinalSession;
    final qActive = q != null && q.isActiveAt(now);
    final rActive = r != null && r.isActiveAt(now);

    final startStatus = qActive ? 'Running' : 'Idle';
    final lastStatus = rActive ? 'Running' : 'Stopped';

    if (rActive) {
      final rem = r!.displayRemainingSecondsAt(now);
      return TimerDisplayState(
        activeTimer: 'LAST_TIMER',
        remainingSeconds: rem,
        totalSeconds: r.totalSeconds,
        isRunning: rem > 0,
        startTimerStatus: startStatus,
        lastTimerStatus: lastStatus,
      );
    }
    if (qActive) {
      final rem = q!.displayRemainingSecondsAt(now);
      return TimerDisplayState(
        activeTimer: 'START_TIMER',
        remainingSeconds: rem,
        totalSeconds: q.totalSeconds,
        isRunning: rem > 0,
        startTimerStatus: startStatus,
        lastTimerStatus: lastStatus,
      );
    }
    return TimerDisplayState(
      activeTimer: 'Idle',
      remainingSeconds: 0,
      totalSeconds: 0,
      isRunning: false,
      startTimerStatus: startStatus,
      lastTimerStatus: lastStatus,
    );
  }

  Future<Map<String, dynamic>> getCurrentTimerStatus() async {
    await _expireSessionsIfNeeded();
    final d = displayState;
    DateTime? startTime;
    if (d.activeTimer == 'LAST_TIMER' && _roundFinalSession != null) {
      startTime = _roundFinalSession!.startedAtUtc;
    } else if (d.activeTimer == 'START_TIMER' && _questionSession != null) {
      startTime = _questionSession!.startedAtUtc;
    }
    return {
      'active_timer': d.activeTimer,
      'remaining_seconds': d.remainingSeconds,
      'original_duration': d.totalSeconds > 0 ? d.totalSeconds : null,
      'start_time': startTime?.toIso8601String(),
      'start_timer_status': d.startTimerStatus,
      'last_timer_status': d.lastTimerStatus,
    };
  }

  Future<void> loadFromPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    _questionSession =
        TimerSession.fromJson(_decodeJson(prefs.getString(_prefsQuestionKey)));
    _roundFinalSession =
        TimerSession.fromJson(_decodeJson(prefs.getString(_prefsRoundFinalKey)));
    await _expireSessionsIfNeeded();
    await _syncLegacyPrefs();
    if ((_questionSession?.isActiveAt(_nowUtcForTimer) ?? false) ||
        (_roundFinalSession?.isActiveAt(_nowUtcForTimer) ?? false)) {
      _ensureTicker();
    }
  }

  static const int driftThresholdSeconds = 2;

  int _remainingFromWindow(Map<String, dynamic>? window) {
    if (window == null || window['active'] != true) return 0;
    final ends = parseUtc(window['timer_end'] as String?);
    if (ends == null) return 0;
    final sec = ends.difference(_nowUtcForTimer).inSeconds;
    return sec < 0 ? 0 : sec;
  }

  TimerSession? _sessionFromWindow(
    Map<String, dynamic>? window,
    TimerSessionKind kind,
  ) {
    if (window == null || window['active'] != true) return null;
    final ends = parseUtc(window['timer_end'] as String?);
    final started = parseUtc(window['timer_start'] as String?);
    if (ends == null || started == null) return null;
    if (!ends.isAfter(_nowUtcForTimer)) return null;
    final duration = parseInt(window['duration_seconds']);
    final total = duration > 0 ? duration : ends.difference(started).inSeconds;
    return TimerSession(
      eventId: window['event_id']?.toString() ?? '',
      kind: kind,
      roundName: window['round_name']?.toString() ?? '',
      startedAtUtc: started,
      endsAtUtc: ends,
      totalSeconds: total,
      questionId: parseInt(window['question_id']),
    );
  }

  /// Fallback when [round_final_window] is inactive but [last_trigger] is a live LAST.
  TimerSession? _sessionFromLastTrigger(
    Map<String, dynamic>? lastTrigger,
    TimerSessionKind kind,
  ) {
    if (lastTrigger == null || kind != TimerSessionKind.roundFinal) return null;
    if (lastTrigger['timer_action'] != 'LAST_TIMER') return null;
    final now = DateTime.now().toUtc();
    final ends = parseUtc(lastTrigger['timer_end'] as String?);
    if (ends == null || !ends.isAfter(now)) return null;
    final started = parseUtc(lastTrigger['timer_start'] as String?);
    final duration = parseInt(lastTrigger['duration_seconds']);
    final ft = parseInt(lastTrigger['final_timer']);
    final total = duration > 0 ? duration : ft.abs();
    if (total <= 0) return null;
    final start = started ?? ends.subtract(Duration(seconds: total));
    return TimerSession(
      eventId: lastTrigger['event_id']?.toString() ?? '',
      kind: kind,
      roundName: lastTrigger['round_name']?.toString() ?? '',
      startedAtUtc: start,
      endsAtUtc: ends,
      totalSeconds: total,
      questionId: parseInt(lastTrigger['question_id']),
    );
  }

  TimerSession? _mergeRoundSessionFromSnapshot(
    Map<String, dynamic> snapshot,
    DateTime now, {
    required bool force,
  }) {
    final rWin = snapshot['round_final_window'] as Map<String, dynamic>?;
    final fromWindow =
        _sessionFromWindow(rWin, TimerSessionKind.roundFinal);
    if (fromWindow != null) return fromWindow;

    final lastTrigger = snapshot['last_trigger'];
    if (lastTrigger is Map<String, dynamic>) {
      final fromTrigger =
          _sessionFromLastTrigger(lastTrigger, TimerSessionKind.roundFinal);
      if (fromTrigger != null) return fromTrigger;
    }

    if (!force && _roundFinalSession?.isActiveAt(now) == true) {
      return _roundFinalSession;
    }
    return null;
  }

  /// True when local sessions differ from server or drift exceeds [driftThresholdSeconds].
  Future<bool> needsSyncFromActiveSnapshot(Map<String, dynamic> snapshot) async {
    updateServerClockOffset(snapshot['server_time_utc'] as String?);
    await _expireSessionsIfNeeded();
    final now = _nowUtcForTimer;

    final qWin = snapshot['question_window'] as Map<String, dynamic>?;
    final rWin = snapshot['round_final_window'] as Map<String, dynamic>?;
    final serverQActive = qWin?['active'] == true;
    final serverRActive = rWin?['active'] == true;
    final localQActive = _questionSession?.isActiveAt(now) ?? false;
    final localRActive = _roundFinalSession?.isActiveAt(now) ?? false;

    if (serverQActive != localQActive) return true;
    if (serverRActive != localRActive) return true;

    if (serverQActive) {
      final serverRem = _remainingFromWindow(qWin);
      final localRem = _questionSession?.remainingSecondsAt(now) ?? 0;
      if ((serverRem - localRem).abs() > driftThresholdSeconds) return true;
    }
    if (serverRActive) {
      final serverRem = _remainingFromWindow(rWin);
      final localRem = _roundFinalSession?.remainingSecondsAt(now) ?? 0;
      if ((serverRem - localRem).abs() > driftThresholdSeconds) return true;
    }
    return false;
  }

  /// Apply server dual-window snapshot (Option C). Use [force] on login/resume/main load.
  Future<void> syncFromActiveSnapshot(
    Map<String, dynamic> snapshot, {
    bool force = false,
  }) async {
    updateServerClockOffset(snapshot['server_time_utc'] as String?);
    final qWin = snapshot['question_window'] as Map<String, dynamic>?;
    final serverQuestionActive = qWin?['active'] == true;
    final prefs = await SharedPreferences.getInstance();

    // Always refresh legacy START prefs when server window is live, even if
    // session drift check would skip the rest of the sync (ECHO uses force=false).
    if (serverQuestionActive && qWin != null) {
      await _persistActiveQuestionWindowPrefs(prefs, qWin);
    }

    if (!force && !await needsSyncFromActiveSnapshot(snapshot)) {
      if (serverQuestionActive) {
        _notify();
      } else if (_questionSession != null) {
        // Server window inactive while local session lingered — reconcile UI.
        _questionSession = null;
        await _persistSessions();
        await _syncLegacyPrefs();
        _stopTickerIfIdle();
        _notify();
      }
      return;
    }

    final now = _nowUtcForTimer;

    var newQuestion =
        _sessionFromWindow(qWin, TimerSessionKind.question);
    if (newQuestion == null &&
        !force &&
        (_questionSession?.isActiveAt(now) ?? false)) {
      // Server explicitly inactive (STOP / slide change) — clear local countdown.
      final serverExplicitInactive =
          qWin != null && qWin['active'] != true;
      if (!serverExplicitInactive) {
        newQuestion = _questionSession;
      }
    }
    _questionSession = newQuestion;
    _roundFinalSession = _mergeRoundSessionFromSnapshot(
      snapshot,
      now,
      force: force,
    );

    final localQuestionActive =
        _questionSession?.isActiveAt(now) ?? false;
    final lastTrigger = snapshot['last_trigger'];
    if (!serverQuestionActive && lastTrigger is Map<String, dynamic>) {
      await _persistLastTriggerFromSnapshot(
        prefs,
        lastTrigger,
        localQuestionActive: localQuestionActive,
        serverQuestionActive: serverQuestionActive,
      );
    }

    await _syncExpiredRoundsFromSnapshot(snapshot, force: force);

    await _persistSessions();
    await _syncLegacyPrefs();
    if ((_questionSession?.isActiveAt(_nowUtcForTimer) ?? false) ||
        (_roundFinalSession?.isActiveAt(_nowUtcForTimer) ?? false)) {
      _ensureTicker();
    } else {
      _stopTickerIfIdle();
    }
    _notify();
  }

  /// Re-apply round completion from server [last_trigger] after login/reconnect.
  Future<void> _syncExpiredRoundsFromSnapshot(
    Map<String, dynamic> snapshot, {
    bool force = false,
  }) async {
    final rWin = snapshot['round_final_window'] as Map<String, dynamic>?;
    if (rWin?['active'] == true) return;

    final lastTrigger = snapshot['last_trigger'];
    if (lastTrigger is! Map<String, dynamic>) return;

    final action = lastTrigger['timer_action']?.toString() ?? '';
    final rn = lastTrigger['round_name']?.toString() ?? '';
    if (rn.isEmpty) return;

    final prefs = await SharedPreferences.getInstance();
    final now = DateTime.now().toUtc();

    if (action == 'LAST_TIMER') {
      final ends = parseUtc(lastTrigger['timer_end'] as String?);
      if (ends != null && !ends.isAfter(now)) {
        await _addRoundFinalTimerExpired(prefs, rn);
      }
      return;
    }

    if (action == 'STOP_TIMER' || action == 'PAUSE_TIMER') {
      final qWin = snapshot['question_window'] as Map<String, dynamic>?;
      final qInactive = qWin?['active'] != true;
      final qid = parseInt(lastTrigger['question_id']);
      final snapshotRoundMode = snapshot['round_mode'] == true;
      final scopeOpen = snapshot['round_scope_open'];
      final clientRoundMode = snapshotRoundMode ||
          scopeOpen == true ||
          clientPrefsIndicateRoundMode(prefs);

      // Login/resume only: show left the round (STOP at slide boundary, not in round mode).
      // Must not run on live STOP between per-question timers in round mode.
      if (force && qInactive && qid == 0 && !clientRoundMode) {
        await _addRoundFinalTimerExpired(prefs, rn);
        return;
      }

      final ft = parseInt(lastTrigger['final_timer']);
      if (ft == 0) return;
      final prevStr = prefs.getString('last_timer_action_data');
      if (prevStr == null) return;
      try {
        final prev = jsonDecode(prevStr) as Map<String, dynamic>;
        if (prev['timer_action']?.toString() == 'LAST_TIMER') {
          await _addRoundFinalTimerExpired(prefs, rn);
        }
      } catch (_) {}
    }
  }

  /// Writes [lastTrigger] to legacy prefs without clobbering an active question id.
  Future<void> _persistActiveQuestionWindowPrefs(
    SharedPreferences prefs,
    Map<String, dynamic> qWin,
  ) async {
    final roundName = qWin['round_name']?.toString() ?? '';
    if (roundName.isEmpty) return;

    final payload = <String, dynamic>{
      'timer_action': 'START_TIME',
      'round_name': roundName,
      'question_id': parseInt(qWin['question_id']),
      'timer_start': qWin['timer_start'],
      'timer_end': qWin['timer_end'],
      'duration_seconds': parseInt(qWin['duration_seconds']),
      'question_timer': parseInt(qWin['question_timer']) > 0
          ? parseInt(qWin['question_timer'])
          : parseInt(qWin['duration_seconds']),
      'final_timer': parseInt(qWin['final_timer']),
      'event_id': qWin['event_id']?.toString() ?? '',
    };
    await prefs.setString('last_timer_action_data', jsonEncode(payload));
    final ft = parseInt(payload['final_timer']);
    if (ft != 0) {
      await prefs.setInt('cached_round_timer', ft);
    }
  }

  Future<void> _persistLastTriggerFromSnapshot(
    SharedPreferences prefs,
    Map<String, dynamic> lastTrigger, {
    required bool localQuestionActive,
    required bool serverQuestionActive,
  }) async {
    final action = lastTrigger['timer_action']?.toString() ?? '';
    final qid = parseInt(lastTrigger['question_id']);
    final stopLike = action == 'STOP_TIMER' || action == 'PAUSE_TIMER';

    if (localQuestionActive &&
        !serverQuestionActive &&
        stopLike &&
        qid == 0) {
      final prevStr = prefs.getString('last_timer_action_data');
      if (prevStr != null) {
        try {
          final prev = jsonDecode(prevStr) as Map<String, dynamic>;
          final prevQid = parseInt(prev['question_id']);
          if (prevQid != 0) {
            final merged = Map<String, dynamic>.from(lastTrigger);
            merged['question_id'] = prevQid;
            if ((merged['round_name']?.toString() ?? '').isEmpty) {
              merged['round_name'] = prev['round_name'];
            }
            await prefs.setString(
              'last_timer_action_data',
              jsonEncode(merged),
            );
            final ft = parseInt(merged['final_timer']);
            if (ft != 0) {
              await prefs.setInt('cached_round_timer', ft);
            }
            return;
          }
        } catch (_) {}
      }
      return;
    }

    await prefs.setString('last_timer_action_data', jsonEncode(lastTrigger));
    final ft = parseInt(lastTrigger['final_timer']);
    if (ft != 0) {
      await prefs.setInt('cached_round_timer', ft);
    }
  }

  Map<String, dynamic>? _decodeJson(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      return jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<void> _persistSessions() async {
    final prefs = await SharedPreferences.getInstance();
    if (_questionSession != null) {
      await prefs.setString(
        _prefsQuestionKey,
        jsonEncode(_questionSession!.toJson()),
      );
    } else {
      await prefs.remove(_prefsQuestionKey);
    }
    if (_roundFinalSession != null) {
      await prefs.setString(
        _prefsRoundFinalKey,
        jsonEncode(_roundFinalSession!.toJson()),
      );
    } else {
      await prefs.remove(_prefsRoundFinalKey);
    }
  }

  /// Keep legacy prefs keys for editability helpers and stored payload merge.
  Future<void> _syncLegacyPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final now = DateTime.now().toUtc();
    final q = _questionSession;
    final r = _roundFinalSession;
    final qActive = q != null && q.isActiveAt(now);
    final rActive = r != null && r.isActiveAt(now);

    if (qActive) {
      await prefs.setString('start_timer_status', 'Running');
      await prefs.setString('start_timer_start_time', q.startedAtUtc.toIso8601String());
      await prefs.setString('start_timer_end_utc', q.endsAtUtc.toIso8601String());
      await prefs.setInt('start_timer_original_duration', q.totalSeconds);
      await prefs.setInt('start_timer_duration', q.remainingSecondsAt(now));
    } else {
      await prefs.setString('start_timer_status', 'Idle');
      await prefs.setInt('start_timer_duration', 0);
      await prefs.remove('start_timer_end_utc');
    }

    if (rActive) {
      await prefs.setString('last_timer_status', 'Running');
      await prefs.setString('last_timer_start_time', r.startedAtUtc.toIso8601String());
      await prefs.setString('last_timer_end_utc', r.endsAtUtc.toIso8601String());
      await prefs.setInt('last_timer_original_duration', r.totalSeconds);
      await prefs.setInt('last_timer_duration', r.remainingSecondsAt(now));
    } else {
      await prefs.setString('last_timer_status', 'Stopped');
      await prefs.setInt('last_timer_duration', 0);
      await prefs.remove('last_timer_end_utc');
    }
  }

  Future<void> reset() async {
    _ticker?.cancel();
    _ticker = null;
    _questionSession = null;
    _roundFinalSession = null;
    final prefs = await SharedPreferences.getInstance();
    // Preserve completed-round markers so answer fields stay locked after logout/login.
    final expiredRounds = prefs.getStringList('rounds_final_timer_expired');
    await prefs.remove(_prefsQuestionKey);
    await prefs.remove(_prefsRoundFinalKey);
    await prefs.setString('start_timer_status', 'Idle');
    await prefs.setString('last_timer_status', 'Idle');
    await prefs.remove('start_timer_duration');
    await prefs.remove('last_timer_duration');
    await prefs.remove('start_timer_original_duration');
    await prefs.remove('last_timer_original_duration');
    await prefs.remove('start_timer_start_time');
    await prefs.remove('last_timer_start_time');
    await prefs.remove('last_timer_action_data');
    await prefs.remove('cached_round_timer');
    await prefs.remove('start_timer_end_utc');
    await prefs.remove('last_timer_end_utc');
    if (expiredRounds != null && expiredRounds.isNotEmpty) {
      await prefs.setStringList('rounds_final_timer_expired', expiredRounds);
    }
    _notify();
  }

  static TimerSession? _sessionFromTrigger({
    required Map<String, dynamic> message,
    required TimerSessionKind kind,
    required int totalSecondsFallback,
  }) {
    if (totalSecondsFallback <= 0) return null;

    final endsAt = parseUtc(message['timer_end'] as String?);
    final startedAt =
        parseUtc(message['timer_start'] as String?) ?? DateTime.now().toUtc();
    final durationFromMsg = parseInt(message['duration_seconds']);
    final total = durationFromMsg > 0 ? durationFromMsg : totalSecondsFallback;

    DateTime ends;
    if (endsAt != null) {
      ends = endsAt;
    } else {
      ends = startedAt.add(Duration(seconds: total));
    }

    final now = DateTime.now().toUtc();
    if (!ends.isAfter(now)) return null;

    return TimerSession(
      eventId: message['event_id']?.toString() ?? '',
      kind: kind,
      roundName: message['round_name']?.toString() ?? '',
      startedAtUtc: startedAt,
      endsAtUtc: ends,
      totalSeconds: total,
      questionId: parseInt(message['question_id']),
    );
  }

  Future<void> applyTrigger(Map<String, dynamic> message) async {
    final timerAction = message['timer_action'] as String?;
    if (timerAction == null) return;

    final prefs = await SharedPreferences.getInstance();

    if (timerAction == 'START_TIMER' || timerAction == 'START_TIME') {
      final ftMsg = parseInt(message['final_timer']);
      final lastRunning =
          (_roundFinalSession?.isActiveAt(DateTime.now().toUtc()) ?? false) ||
              (prefs.getString('last_timer_status') ?? '') == 'Running';
      if (ftMsg == 0 && !lastRunning) {
        await prefs.remove('cached_round_timer');
      }
    }

    final payloadToStore =
        await mergeTimerPayloadForStorage(prefs, message, timerAction);
    final ftVal = parseInt(payloadToStore['final_timer']);
    final shouldStore = timerAction != 'STOP_TIMER' || ftVal > 0;
    if (shouldStore) {
      await prefs.setString('last_timer_action_data', jsonEncode(payloadToStore));
    }

    switch (timerAction) {
      case 'START_TIME':
      case 'START_TIMER':
        await _applyStart(message, prefs);
        break;
      case 'LAST_TIMER':
        await _applyLast(message, prefs);
        break;
      case 'STOP_TIMER':
      case 'PAUSE_TIMER':
        await _applyStop(message, prefs, ftVal);
        break;
    }

    await _persistSessions();
    await _syncLegacyPrefs();
    _ensureTicker();
    _notify();
  }

  Future<void> _applyStart(
    Map<String, dynamic> message,
    SharedPreferences prefs,
  ) async {
    final typeGame = parseInt(message['final_timer']);
    final roundModeSlideStart = typeGame != 0;

    if (roundModeSlideStart) {
      final rn = message['round_name']?.toString() ?? '';
      final scopeOpen = message['round_scope_open'] == true;
      final expired =
          rn.isNotEmpty && await isRoundFinalTimerExpired(rn);
      // Do not clear expired on post-round slides; server sets round_scope_open when reopening.
      if (rn.isNotEmpty && (scopeOpen || !expired)) {
        await _removeRoundFinalTimerExpired(prefs, rn);
      }
    }

    if (!roundModeSlideStart) {
      _roundFinalSession = null;
      await prefs.setString('last_timer_status', 'Idle');
    }

    final questionTimer = parseInt(message['question_timer']);
    final session = _sessionFromTrigger(
      message: message,
      kind: TimerSessionKind.question,
      totalSecondsFallback: questionTimer,
    );
    _questionSession = session;
  }

  Future<void> _applyLast(
    Map<String, dynamic> message,
    SharedPreferences prefs,
  ) async {
    _questionSession = null;
    await prefs.setString('start_timer_status', 'Stopped');
    await prefs.remove('start_timer_end_utc');

    final finalTimer = parseInt(message['final_timer']);
    final absTotal = finalTimer != 0 ? finalTimer.abs() : 0;
    final rn = message['round_name']?.toString() ?? '';
    if (rn.isNotEmpty) {
      await _removeRoundFinalTimerExpired(prefs, rn);
    }

    final session = _sessionFromTrigger(
      message: message,
      kind: TimerSessionKind.roundFinal,
      totalSecondsFallback: absTotal,
    );
    _roundFinalSession = session;

    if (session == null && rn.isNotEmpty) {
      await _addRoundFinalTimerExpired(prefs, rn);
    }
  }

  Future<void> _applyStop(
    Map<String, dynamic> message,
    SharedPreferences prefs,
    int ftVal,
  ) async {
    if (message['server_stop'] == true) {
      final expiredKind = message['expired_kind']?.toString() ?? 'question';
      if (expiredKind == 'round_final') {
        _questionSession = null;
        await prefs.remove('start_timer_end_utc');
        final rn = _roundFinalSession?.roundName.trim() ??
            (message['round_name'] as String?)?.trim() ??
            '';
        _roundFinalSession = null;
        await prefs.remove('last_timer_end_utc');
        if (rn.isNotEmpty) {
          await _addRoundFinalTimerExpired(prefs, rn);
        }
      } else {
        _questionSession = null;
        await prefs.remove('start_timer_end_utc');
      }
      return;
    }

    _questionSession = null;
    await prefs.remove('start_timer_end_utc');

    final stopQid = parseInt(message['question_id']);
    final isPresentationGapStop =
        stopQid == 0 && message['server_stop'] != true;
    if (isPresentationGapStop && _shouldTreatStopAsMidRoundGap(message, prefs)) {
      // VBF transition STOP between questions; round scope still open on server.
      return;
    }

    final isRoundModeStop =
        storedTimerPayloadIndicatesRoundMode(prefs) || ftVal > 0;

    if (isRoundModeStop) {
      final now = DateTime.now().toUtc();
      final rActive = _roundFinalSession?.isActiveAt(now) ?? false;
      if (rActive && _roundFinalSession != null) {
        final stopRoundName = (message['round_name'] as String?)?.trim() ?? '';
        final lastRoundName = _roundFinalSession!.roundName.trim();
        final roundMatches = stopRoundName.isEmpty ||
            lastRoundName.isEmpty ||
            roundNameKeysMatch(stopRoundName, lastRoundName);

        if (roundMatches) {
          final rn = _roundFinalSession!.roundName;
          _roundFinalSession = null;
          await prefs.remove('last_timer_end_utc');
          await _finalizeRoundClosed(prefs, rn);
        }
      } else if (_messageRoundScopeOpen(message) == false) {
        final rn = (message['round_name'] as String?)?.trim() ?? '';
        await _finalizeRoundClosed(prefs, rn);
      }
      return;
    }

    _roundFinalSession = null;
    await prefs.remove('last_timer_end_utc');
  }

  static bool? _messageRoundScopeOpen(Map<String, dynamic> message) {
    final v = message['round_scope_open'];
    if (v == true) return true;
    if (v == false) return false;
    return null;
  }

  /// True for VBF STOP between per-question slides (round still open).
  @visibleForTesting
  static bool shouldTreatStopAsMidRoundGapForTest(
    Map<String, dynamic> message,
    SharedPreferences prefs,
  ) =>
      _shouldTreatStopAsMidRoundGap(message, prefs);

  static bool _shouldTreatStopAsMidRoundGap(
    Map<String, dynamic> message,
    SharedPreferences prefs,
  ) {
    final scope = _messageRoundScopeOpen(message);
    if (scope == true) return true;
    if (scope == false) return false;
    if ((prefs.getString('last_timer_status') ?? '') == 'Running') {
      return false;
    }
    return clientPrefsIndicateRoundMode(prefs);
  }

  static Future<void> _finalizeRoundClosed(
    SharedPreferences prefs,
    String roundName,
  ) async {
    if (roundName.isEmpty) return;
    await _addRoundFinalTimerExpired(prefs, roundName);
    await prefs.remove('cached_round_timer');
  }

  /// Round mode (type_game != 0) from cached prefs — not per-question START/STOP alone.
  static bool clientPrefsIndicateRoundMode(SharedPreferences prefs) {
    if ((prefs.getInt('cached_round_timer') ?? 0) != 0) {
      return true;
    }
    return storedTimerPayloadIndicatesRoundMode(prefs);
  }

  static bool storedTimerPayloadIndicatesRoundMode(SharedPreferences prefs) {
    try {
      final rawPayload = prefs.getString('last_timer_action_data');
      if (rawPayload == null) return false;
      final lm = jsonDecode(rawPayload) as Map<String, dynamic>;
      return parseInt(lm['final_timer']) != 0;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>> mergeTimerPayloadForStorage(
    SharedPreferences prefs,
    Map<String, dynamic> message,
    String timerAction,
  ) async {
    final payload = Map<String, dynamic>.from(message);
    var ft = parseInt(payload['final_timer']);

    if (ft == 0 &&
        (timerAction == 'START_TIMER' ||
            timerAction == 'START_TIME' ||
            timerAction == 'LAST_TIMER')) {
      final lastRunning =
          (prefs.getString('last_timer_status') ?? '') == 'Running';
      if (lastRunning) {
        final cached = prefs.getInt('cached_round_timer') ?? 0;
        if (cached != 0) {
          ft = cached;
          payload['final_timer'] = cached;
        } else {
          final prevStr = prefs.getString('last_timer_action_data');
          if (prevStr != null) {
            try {
              final prev = jsonDecode(prevStr) as Map<String, dynamic>;
              final prevFt = parseInt(prev['final_timer']);
              if (prevFt != 0) {
                ft = prevFt;
                payload['final_timer'] = prevFt;
              }
            } catch (_) {}
          }
        }
      } else {
        final prevStr = prefs.getString('last_timer_action_data');
        if (prevStr != null) {
          try {
            final prev = jsonDecode(prevStr) as Map<String, dynamic>;
            final prevFt = parseInt(prev['final_timer']);
            if (prevFt != 0 &&
                (timerAction == 'LAST_TIMER' ||
                    parseInt(message['final_timer']) != 0)) {
              ft = prevFt;
              payload['final_timer'] = prevFt;
            }
          } catch (_) {}
        }
      }
    }

    if (ft != 0) {
      await prefs.setInt('cached_round_timer', ft);
    }

    if (timerAction == 'LAST_TIMER' && ft != 0) {
      final rn = message['round_name'] as String? ?? '';
      if (rn.isNotEmpty) {
        await _removeRoundFinalTimerExpired(prefs, rn);
      }
    }

    return payload;
  }

  static Future<void> _addRoundFinalTimerExpired(
    SharedPreferences prefs,
    String roundName,
  ) async {
    final key = 'rounds_final_timer_expired';
    final existing = prefs.getStringList(key) ?? [];
    if (existing.any((r) => roundNameKeysMatch(r, roundName))) return;
    existing.add(roundName.trim());
    await prefs.setStringList(key, existing);
  }

  static Future<void> _removeRoundFinalTimerExpired(
    SharedPreferences prefs,
    String roundName,
  ) async {
    final key = 'rounds_final_timer_expired';
    final existing = prefs.getStringList(key) ?? [];
    final filtered =
        existing.where((r) => !roundNameKeysMatch(r, roundName)).toList();
    if (filtered.length != existing.length) {
      await prefs.setStringList(key, filtered);
    }
  }

  static Future<bool> isRoundFinalTimerExpired(String roundName) async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getStringList('rounds_final_timer_expired') ?? [];
    return existing.any((r) => roundNameKeysMatch(r, roundName));
  }
}
