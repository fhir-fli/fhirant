import 'package:fhirant_server/src/auth/role_scopes.dart';
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:test/test.dart';

void main() {
  group('SmartScope.parse', () {
    test('parses user/Patient.cruds', () {
      final scope = SmartScope.parse('user/Patient.cruds');
      expect(scope, isNotNull);
      expect(scope!.context, 'user');
      expect(scope.resourceType, 'Patient');
      expect(scope.permissions, containsAll(['c', 'r', 'u', 'd', 's']));
    });

    test('parses user/Patient.rs (read+search)', () {
      final scope = SmartScope.parse('user/Patient.rs');
      expect(scope, isNotNull);
      expect(scope!.permissions, equals({'r', 's'}));
    });

    test('parses system/*.*', () {
      final scope = SmartScope.parse('system/*.*');
      expect(scope, isNotNull);
      expect(scope!.context, 'system');
      expect(scope.resourceType, '*');
      expect(scope.permissions, containsAll(['c', 'r', 'u', 'd', 's']));
    });

    test('parses patient/Observation.r', () {
      final scope = SmartScope.parse('patient/Observation.r');
      expect(scope, isNotNull);
      expect(scope!.context, 'patient');
      expect(scope.resourceType, 'Observation');
      expect(scope.permissions, equals({'r'}));
    });

    test('returns null for invalid context', () {
      expect(SmartScope.parse('admin/Patient.r'), isNull);
    });

    test('returns null for missing dot', () {
      expect(SmartScope.parse('user/Patient'), isNull);
    });

    test('returns null for empty permissions', () {
      expect(SmartScope.parse('user/Patient.'), isNull);
    });

    test('returns null for invalid permission character', () {
      expect(SmartScope.parse('user/Patient.x'), isNull);
    });

    test('returns null for empty string', () {
      expect(SmartScope.parse(''), isNull);
    });

    test('returns null for no slash', () {
      expect(SmartScope.parse('Patient.r'), isNull);
    });
  });

  group('SmartScopeEnforcer.defaultScopesForRole', () {
    test('admin gets system/*.*', () {
      final scopes = SmartScopeEnforcer.defaultScopesForRole('admin');
      expect(scopes, equals(['system/*.*']));
    });

    // Grey 2026-12-26: a clinician holds a list, not user/*.*
    // (auth/role_scopes.dart; test/auth/role_scopes_test.dart).
    test('clinician gets the clinician list', () {
      final scopes = SmartScopeEnforcer.defaultScopesForRole('clinician');
      expect(scopes, equals(clinicianScopes));
      expect(scopes, isNot(contains('user/*.*')));
    });

    test('readonly gets user/*.rs', () {
      final scopes = SmartScopeEnforcer.defaultScopesForRole('readonly');
      expect(scopes, equals(['user/*.rs']));
    });

    test('unknown role defaults to readonly', () {
      final scopes = SmartScopeEnforcer.defaultScopesForRole('unknown');
      expect(scopes, equals(['user/*.rs']));
    });
  });

  group('SmartScopeEnforcer.isAuthorized', () {
    test('wildcard type + wildcard perm authorizes anything', () {
      expect(
        SmartScopeEnforcer.isAuthorized(['system/*.*'], 'Patient', 'c'),
        isTrue,
      );
      expect(
        SmartScopeEnforcer.isAuthorized(['system/*.*'], 'Observation', 'd'),
        isTrue,
      );
    });

    test('specific type only matches that type', () {
      expect(
        SmartScopeEnforcer.isAuthorized(['user/Patient.r'], 'Patient', 'r'),
        isTrue,
      );
      expect(
        SmartScopeEnforcer.isAuthorized(['user/Patient.r'], 'Observation', 'r'),
        isFalse,
      );
    });

    test('permission subset enforced', () {
      expect(
        SmartScopeEnforcer.isAuthorized(['user/Patient.rs'], 'Patient', 'r'),
        isTrue,
      );
      expect(
        SmartScopeEnforcer.isAuthorized(['user/Patient.rs'], 'Patient', 's'),
        isTrue,
      );
      expect(
        SmartScopeEnforcer.isAuthorized(['user/Patient.rs'], 'Patient', 'c'),
        isFalse,
      );
      expect(
        SmartScopeEnforcer.isAuthorized(['user/Patient.rs'], 'Patient', 'd'),
        isFalse,
      );
    });

    test('multiple scopes — any match authorizes', () {
      final scopes = ['user/Patient.r', 'user/Observation.cruds'];
      expect(
        SmartScopeEnforcer.isAuthorized(scopes, 'Observation', 'c'),
        isTrue,
      );
      expect(
        SmartScopeEnforcer.isAuthorized(scopes, 'Patient', 'r'),
        isTrue,
      );
      expect(
        SmartScopeEnforcer.isAuthorized(scopes, 'Patient', 'c'),
        isFalse,
      );
    });

    test('invalid scope strings are skipped', () {
      expect(
        SmartScopeEnforcer.isAuthorized(
          ['garbage', 'user/Patient.r'],
          'Patient',
          'r',
        ),
        isTrue,
      );
    });

    test('empty scopes denies everything', () {
      expect(
        SmartScopeEnforcer.isAuthorized([], 'Patient', 'r'),
        isFalse,
      );
    });
  });

  group('SmartScopeEnforcer.methodToPermission', () {
    test('GET type-level is search', () {
      expect(SmartScopeEnforcer.methodToPermission('GET', '/Patient'), 's');
    });

    test('GET instance-level is read', () {
      expect(SmartScopeEnforcer.methodToPermission('GET', '/Patient/123'), 'r');
    });

    test('POST type-level is create', () {
      expect(SmartScopeEnforcer.methodToPermission('POST', '/Patient'), 'c');
    });

    test('POST _search is a search, type- and system-level', () {
      expect(
        SmartScopeEnforcer.methodToPermission('POST', '/Patient/_search'),
        's',
      );
      expect(SmartScopeEnforcer.methodToPermission('POST', '/_search'), 's');
    });

    test(r'$meta-add and $meta-delete are updates', () {
      expect(
        SmartScopeEnforcer.methodToPermission('POST', r'/Patient/1/$meta-add'),
        'u',
      );
      expect(
        SmartScopeEnforcer.methodToPermission(
          'POST',
          r'/Patient/1/$meta-delete',
        ),
        'u',
      );
      expect(
        SmartScopeEnforcer.methodToPermission('GET', r'/Patient/1/$meta'),
        'r',
      );
    });

    test('PUT is update', () {
      expect(SmartScopeEnforcer.methodToPermission('PUT', '/Patient/123'), 'u');
    });

    test('PATCH is update', () {
      expect(
        SmartScopeEnforcer.methodToPermission('PATCH', '/Patient/123'),
        'u',
      );
    });

    test('DELETE is delete', () {
      expect(
        SmartScopeEnforcer.methodToPermission('DELETE', '/Patient/123'),
        'd',
      );
    });

    test('auth routes return null', () {
      expect(
        SmartScopeEnforcer.methodToPermission('POST', '/auth/login'),
        isNull,
      );
    });

    test('metadata returns null', () {
      expect(SmartScopeEnforcer.methodToPermission('GET', '/metadata'), isNull);
    });

    test('.well-known returns null', () {
      expect(
        SmartScopeEnforcer.methodToPermission(
          'GET',
          '/.well-known/smart-configuration',
        ),
        isNull,
      );
    });
  });

  group('SmartScopeEnforcer.resourceTypeFromPath', () {
    test('extracts Patient from /Patient', () {
      expect(SmartScopeEnforcer.resourceTypeFromPath('/Patient'), 'Patient');
    });

    test('extracts Patient from /Patient/123', () {
      expect(
        SmartScopeEnforcer.resourceTypeFromPath('/Patient/123'),
        'Patient',
      );
    });

    test('returns null for root', () {
      expect(SmartScopeEnforcer.resourceTypeFromPath('/'), isNull);
    });

    test(r'returns null for $operations', () {
      expect(SmartScopeEnforcer.resourceTypeFromPath(r'/$export'), isNull);
    });

    test('returns null for auth', () {
      expect(SmartScopeEnforcer.resourceTypeFromPath('/auth/login'), isNull);
    });

    test('returns null for metadata', () {
      expect(SmartScopeEnforcer.resourceTypeFromPath('/metadata'), isNull);
    });
  });

  group('SmartScopeEnforcer.isPrivilegedSystemOperation', () {
    test('flags root system operations', () {
      for (final path in [
        r'/$backup',
        r'/$restore',
        r'/$export',
      ]) {
        expect(
          SmartScopeEnforcer.isPrivilegedSystemOperation(path),
          isTrue,
          reason: path,
        );
      }
    });

    test('the export job routes are owner-checked, not admin-only', () {
      // REVIEW-2026-09-08 row 12: the handler answers the job's owner and
      // system authority; the middleware no longer demands admin.
      for (final path in [
        r'/$export-poll-status/abc',
        r'/$export-file/abc/Patient.ndjson',
      ]) {
        expect(SmartScopeEnforcer.isPrivilegedSystemOperation(path), isFalse);
        expect(SmartScopeEnforcer.isOwnerCheckedOperation(path), isTrue);
        expect(SmartScopeEnforcer.isRootDataOperation(path), isTrue);
      }
    });

    test('does not flag instance/type-scoped operations', () {
      for (final path in [
        r'/Patient/$export', // patient-level: governed by resource scope
        r'/Group/g1/$export', // group-level
        r'/Patient/123/$everything',
        r'/CodeSystem/$lookup',
        r'/$validate', // compute op, not a whole-DB dump/overwrite
        r'/$cql',
        '/Patient',
        '/',
      ]) {
        expect(
          SmartScopeEnforcer.isPrivilegedSystemOperation(path),
          isFalse,
          reason: path,
        );
      }
    });

    test('tolerates a missing leading slash', () {
      expect(
        SmartScopeEnforcer.isPrivilegedSystemOperation(r'$backup'),
        isTrue,
      );
    });
  });

  group('SmartScopeEnforcer.isSystemAuthorized', () {
    test('admin role is always authorized', () {
      expect(SmartScopeEnforcer.isSystemAuthorized([], 'admin'), isTrue);
    });

    test('a system/ scope authorizes a non-admin role', () {
      expect(
        SmartScopeEnforcer.isSystemAuthorized(['system/*.rs'], 'clinician'),
        isTrue,
      );
    });

    test('a system/ scope on one type is not system authority', () {
      // A phone signed in as itself holds `system/AuditEvent.c` to send its
      // access log. Any system/ scope used to be system authority, so that
      // token could run `$backup`, `$restore` and `$sync`.
      expect(
        SmartScopeEnforcer.isSystemAuthorized(['system/AuditEvent.c'], 'app'),
        isFalse,
      );
      expect(
        SmartScopeEnforcer.isSystemAuthorized(['system/Patient.rs'], 'app'),
        isFalse,
      );
    });

    test('user/ and patient/ scopes are not sufficient', () {
      expect(
        SmartScopeEnforcer.isSystemAuthorized(['user/*.*'], 'clinician'),
        isFalse,
      );
      expect(
        SmartScopeEnforcer.isSystemAuthorized(['patient/*.rs'], 'readonly'),
        isFalse,
      );
    });

    test('readonly with default scopes is not authorized', () {
      expect(
        SmartScopeEnforcer.isSystemAuthorized(['user/*.rs'], 'readonly'),
        isFalse,
      );
    });
  });

  group('SmartScopeEnforcer.grantScopes', () {
    test('a narrower request within the grant is issued as asked', () {
      expect(
        SmartScopeEnforcer.grantScopes(['user/Patient.rs'], ['user/*.*']),
        ['user/Patient.rs'],
      );
    });

    test('permissions are intersected, never widened', () {
      expect(
        SmartScopeEnforcer.grantScopes(['user/*.cruds'], ['user/*.rs']),
        ['user/*.rs'],
      );
    });

    test('a broader context than the grant is dropped', () {
      expect(
        SmartScopeEnforcer.grantScopes(['system/*.*'], ['user/*.*']),
        isEmpty,
      );
    });

    test('a narrower context than the grant is covered', () {
      expect(
        SmartScopeEnforcer.grantScopes(
          ['patient/Observation.r'],
          ['user/*.rs'],
        ),
        ['patient/Observation.r'],
      );
    });

    test('patient scopes need a patient to confine them to', () {
      expect(
        SmartScopeEnforcer.grantScopes(
          ['patient/*.rs'],
          ['user/*.rs'],
          patientContext: false,
        ),
        isEmpty,
      );
    });

    test('launch and OpenID scopes pass through; resourceScopesOf drops them',
        () {
      final granted = SmartScopeEnforcer.grantScopes(
        ['openid', 'fhirUser', 'launch/patient', 'user/*.rs'],
        ['user/*.*'],
      );
      expect(granted, ['openid', 'fhirUser', 'launch/patient', 'user/*.rs']);
      expect(SmartScopeEnforcer.resourceScopesOf(granted), ['user/*.rs']);
    });

    test('an empty request means the whole grant', () {
      expect(
        SmartScopeEnforcer.grantScopes([], ['user/*.rs', 'user/Patient.u']),
        ['user/*.rs', 'user/Patient.u'],
      );
    });
  });
}
