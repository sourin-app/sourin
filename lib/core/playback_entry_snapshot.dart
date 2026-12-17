import 'models.dart';

/// Data fetched while choosing the entry episode. This belongs to one page
/// entry, so retrying or switching work still asks the provider for fresh data.
class PlaybackEntrySnapshot {
  PlaybackEntrySnapshot({
    required this.provider,
    required this.id,
    required this.detail,
    this.sourceCode,
    this.refreshedHistoryPosition,
    this.catalogueSource,
    List<Episode>? catalogue,
  }) : catalogue = catalogue == null ? null : List.unmodifiable(catalogue);

  final String provider;
  final String id;
  final MediaDetail detail;
  final String? sourceCode;
  final Duration? refreshedHistoryPosition;
  final String? catalogueSource;
  final List<Episode>? catalogue;

  bool matches(String provider, String id) =>
      this.provider == provider && this.id == id;
}
