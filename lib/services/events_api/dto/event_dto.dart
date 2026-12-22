import '../../../models/event.dart';

/// URI scheme stamped on [SportEvent.links] for events sourced from the Worker
/// API. The composite stream resolver uses it to route stream resolution to the
/// API instead of the legacy encrypted-link path.
const String kWorkerEventLinkScheme = 'workerapi://';

String workerLinkForEvent(String eventId) => '$kWorkerEventLinkScheme$eventId';

bool isWorkerEventLink(String? links) =>
    links != null && links.startsWith(kWorkerEventLinkScheme);

String workerEventIdFromLink(String links) =>
    links.substring(kWorkerEventLinkScheme.length);

/// Wire model of one entry in `event.json` (`events[]`) or
/// `GET /api/v1/events*` (`data[]`).
class EventDto {
  const EventDto({
    required this.id,
    required this.category,
    required this.eventName,
    required this.teamA,
    required this.teamB,
    required this.startTime,
    required this.status,
    this.categoryLogo,
    this.teamAFlag,
    this.teamBFlag,
    this.eventLogo,
    this.endTime,
    this.isHot = false,
    this.priority = 0,
    this.strokeColor,
    this.streamNames = const [],
    this.hasStreams = false,
    this.inlineStreams = const [],
  });

  final String id;
  final String category;
  final String? categoryLogo;
  final String eventName;
  final String teamA;
  final String teamB;
  final String? teamAFlag;
  final String? teamBFlag;
  final String? eventLogo;
  final DateTime startTime;
  final DateTime? endTime;
  final String status;
  final bool isHot;
  final int priority;
  final String? strokeColor;
  final List<String> streamNames;
  final bool hasStreams;
  final List<Map<String, dynamic>> inlineStreams;

  /// Returns `null` for rows that can't be rendered (no id / unparsable start).
  static EventDto? tryParse(Map<String, dynamic> json) {
    final id = (json['id'] as String?)?.trim() ?? '';
    final start = DateTime.tryParse('${json['startTime'] ?? ''}');
    if (id.isEmpty || start == null) return null;

    final endIso = json['endTime'] ?? json['estimatedEndTime'];
    final rawStreams = json['streams'];
    final inlineStreams = rawStreams is List
        ? rawStreams
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .toList(growable: false)
        : const <Map<String, dynamic>>[];
    final names = json['streamNames'];
    final parsedNames = names is List && names.isNotEmpty
        ? names.map((e) => '$e').toList(growable: false)
        : inlineStreams
            .map((m) => _str(m['name']))
            .whereType<String>()
            .toList(growable: false);
    final hasStreams =
        (json['hasStreams'] as bool? ?? false) || inlineStreams.isNotEmpty;
    return EventDto(
      id: id,
      category: _str(json['category']) ?? 'Sports',
      categoryLogo: _str(json['categoryLogo']),
      eventName: _str(json['eventName']) ?? '',
      teamA: _str(json['teamA']) ?? 'TBD',
      teamB: _str(json['teamB']) ?? 'TBD',
      teamAFlag: _str(json['teamAFlag']),
      teamBFlag: _str(json['teamBFlag']),
      eventLogo: _str(json['eventLogo']),
      startTime: start.toUtc(),
      endTime: endIso == null ? null : DateTime.tryParse('$endIso')?.toUtc(),
      status: _str(json['status']) ?? 'upcoming',
      isHot: json['isHot'] as bool? ?? false,
      priority: (json['priority'] as num?)?.toInt() ?? 0,
      strokeColor: _str(json['strokeColor']),
      streamNames: parsedNames,
      hasStreams: hasStreams,
      inlineStreams: inlineStreams,
    );
  }

  SportEvent toSportEvent() {
    return SportEvent(
      id: id,
      sport: category,
      league: eventName,
      homeTeam: Team(name: teamA, flag: teamAFlag),
      awayTeam: Team(name: teamB, flag: teamBFlag),
      startTime: startTime,
      endTime: endTime,
      // Feed/Worker normalizes to live|upcoming|ended; SportEvent re-derives
      // live/ended from the clock between polls.
      status: status,
      linkNames: streamNames,
      links: hasStreams ? workerLinkForEvent(id) : null,
      inlineStreams: inlineStreams,
      banner: eventLogo,
      categoryLogo: categoryLogo,
      strokeColor: strokeColor,
      isFeatured: isHot,
      sortOrder: priority,
    );
  }

  static String? _str(dynamic v) {
    final s = v is String ? v.trim() : null;
    return (s == null || s.isEmpty) ? null : s;
  }
}
