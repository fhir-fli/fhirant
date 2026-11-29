import 'dart:async';

import 'package:fhirant/src/screens/administration_screen.dart';
import 'package:fhirant/src/state/admin_session.dart';
import 'package:fhirant/src/widgets/accounts_view.dart' show clock;
import 'package:fhirant_server/fhirant_server.dart'
    show IndexingRecord, SearchIndexReport, StoredSearchParameter;
import 'package:material_ui/material_ui.dart';

/// The uploaded search parameters and where the store stands in indexing
/// by each. A saved `SearchParameter` is indexed by itself, in the
/// background, as HAPI FHIR does by default (fhir_db 0.15.7), so there is
/// nothing to start here: the tab reports. It reads
/// `admin/search-parameters` through `DeviceConsole`, and asks again while
/// anything waits or runs.
class SearchIndexView extends StatefulWidget {
  const SearchIndexView({
    required this.session,
    this.pollEvery = const Duration(seconds: 2),
    super.key,
  });
  final AdminSession session;

  /// How often the record is asked for while indexing is under way.
  final Duration pollEvery;

  @override
  State<SearchIndexView> createState() => _SearchIndexViewState();
}

class _SearchIndexViewState extends State<SearchIndexView> {
  SearchIndexReport? _report;
  String? _error;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final session = widget.session.session;
    if (session == null) return;
    final console = await widget.session.console();
    final result = await console.searchParameters(session);
    if (!mounted) return;
    if (!result.ok) {
      if (result.refusal!.status == 401) {
        await handleRefusal(context, widget.session, result);
      } else {
        setState(() => _error = result.refusal!.message);
      }
      return;
    }
    setState(() {
      _report = result.value;
      _error = null;
    });
    _poll?.cancel();
    if (_report!.busy) {
      _poll = Timer(widget.pollEvery, () => unawaited(_load()));
    }
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    if (_error != null) return Center(child: Text(_error!));
    if (report == null) return const Center(child: CircularProgressIndicator());
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          if (report.parameters.isEmpty && report.removed.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'No search parameter has been uploaded. Searches use the '
                'ones FHIR defines. An uploaded SearchParameter is indexed '
                'by itself, and shows here.',
                key: Key('no-search-parameters'),
              ),
            ),
          for (final p in report.parameters) SearchParameterTile(parameter: p),
          if (report.removed.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text(
                'Removed',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
          for (final r in report.removed)
            ListTile(
              key: Key('removed-${r.code}'),
              leading: const Icon(Icons.delete_outline),
              title: Text(r.code),
              subtitle: Text(
                'No longer uploaded: its index entries are removed.\n'
                '${indexingLine(r.indexing)}',
              ),
              isThreeLine: true,
            ),
        ],
      ),
    );
  }
}

/// One stored search parameter: what it is, and how its indexing stands.
class SearchParameterTile extends StatelessWidget {
  const SearchParameterTile({required this.parameter, super.key});
  final StoredSearchParameter parameter;

  @override
  Widget build(BuildContext context) {
    final p = parameter;
    final error = Theme.of(context).colorScheme.error;
    final lines = <String>[
      if (p.use == 'indexed') ...[
        '${p.type} on ${p.bases.join(', ')}',
        p.expression ?? '',
        if (p.indexing != null) indexingLine(p.indexing!),
      ],
      if (p.use == 'inactive')
        'Not used: its status is ${p.status ?? 'missing'}, not active.',
      if (p.use == 'rejected') 'Not used: ${p.reason}',
    ];
    final failed = p.use == 'rejected' || p.indexing?.state == 'failed';
    return ListTile(
      key: Key('search-parameter-${p.id}'),
      leading: Icon(
        switch ((p.use, p.indexing?.state)) {
          ('rejected', _) => Icons.error_outline,
          ('inactive', _) => Icons.pause_circle_outline,
          (_, 'failed') => Icons.error_outline,
          (_, 'waiting' || 'running') => Icons.hourglass_top,
          _ => Icons.check_circle_outline,
        },
        color: failed ? error : null,
      ),
      title: Text(p.code ?? p.id),
      subtitle: Text(
        lines.join('\n'),
        style: failed ? TextStyle(color: error) : null,
      ),
      isThreeLine: lines.length > 1,
    );
  }
}

/// One line for an indexing record, times on the 24-hour clock.
String indexingLine(IndexingRecord i) => switch (i.state) {
      'running' => 'Indexing now, since ${clock(i.runningSince ?? i.queued)}',
      'waiting' when i.interrupted =>
        'Indexing that began ${clock(i.runningSince ?? i.queued)} stopped '
            'before it finished; it starts again by itself',
      'waiting' => 'Waiting to be indexed, since ${clock(i.queued)}',
      'failed' => 'Indexing failed at ${clock(i.finished ?? i.queued)}: '
          '${i.error ?? 'no reason given'}',
      _ => 'Indexed: read ${i.resourcesRead ?? 0} records, '
          'finished ${clock(i.finished ?? i.queued)}',
    };
