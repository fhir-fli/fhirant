import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

/// A phone's token lasts five minutes and a first sync runs longer: on a
/// 401 the endpoint signs in again once and sends the request again.
void main() {
  test('a 401 renews the token once and sends again with the new one',
      () async {
    final seen = <String?>[];
    final client = MockClient((request) async {
      seen.add(request.headers['authorization']);
      return http.Response(
        '{}',
        request.headers['authorization'] == 'Bearer new' ? 200 : 401,
      );
    });
    var renewals = 0;
    final endpoint = RemoteEndpoint(
      Uri.parse('https://main-server.example'),
      token: 'old',
      client: client,
      renewToken: () async {
        renewals++;
        return 'new';
      },
    );
    final reply = await endpoint.send('GET', '_history');
    expect(reply.status, 200);
    expect(seen, ['Bearer old', 'Bearer new']);
    expect(renewals, 1);
  });

  test('a second 401 is returned, not retried without end', () async {
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      return http.Response('{}', 401);
    });
    final endpoint = RemoteEndpoint(
      Uri.parse('https://main-server.example'),
      token: 'old',
      client: client,
      renewToken: () async => 'still refused',
    );
    expect((await endpoint.send('GET', '_history')).status, 401);
    expect(calls, 2);
  });
}
