import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

void main() {
  group('an account waiting for its owner', () {
    late FhirAntDb db;
    late int id;

    setUp(() async {
      db = FhirAntDb(NativeDatabase.memory());
      id = await db.createUser(
        username: 'owner',
        passwordHash: 'nobody-knows',
        salt: 's0',
        awaitingOwnerUntil: DateTime.now().add(const Duration(hours: 12)),
      );
    });

    tearDown(() => db.close());

    Future<User> row() async => (await db.getUserById(id))!;

    test(
        'holds the password its owner sends, and the right code makes it '
        'the account password', () async {
      expect(await db.holdClaim('owner', 'mine', 's1', 'BCDFGHJK'), isTrue);
      expect((await row()).claimSent, isTrue);
      expect((await row()).passwordHash, 'nobody-knows');
      expect(
          await db.approveClaim(
            id,
            'BCDFGHJK',
            vouchedBy: FhirAntDb.vouchedByNobodyKnown,
          ),
          ClaimApproval.approved);
      final after = await row();
      expect(after.passwordHash, 'mine');
      expect(after.salt, 's1');
      expect(after.awaitingOwnerUntil, isNull);
      expect(after.claimSent, isFalse);
      expect(
          await db.approveClaim(
            id,
            'BCDFGHJK',
            vouchedBy: FhirAntDb.vouchedByNobodyKnown,
          ),
          ClaimApproval.notAwaiting);
    });

    test('a wrong code drops the password the owner sent', () async {
      await db.holdClaim('owner', 'mine', 's1', 'BCDFGHJK');
      expect(
          await db.approveClaim(
            id,
            'BCDFGHJL',
            vouchedBy: FhirAntDb.vouchedByNobodyKnown,
          ),
          ClaimApproval.wrongCode);
      expect((await row()).claimSent, isFalse);
      expect(
          await db.approveClaim(
            id,
            'BCDFGHJK',
            vouchedBy: FhirAntDb.vouchedByNobodyKnown,
          ),
          ClaimApproval.nothingSent);
      expect((await row()).passwordHash, 'nobody-knows');
    });

    test('a later password replaces the earlier one', () async {
      await db.holdClaim('owner', 'first', 's1', 'BBBBBBBB');
      await db.holdClaim('owner', 'second', 's2', 'CCCCCCCC');
      expect(
          await db.approveClaim(
            id,
            'BBBBBBBB',
            vouchedBy: FhirAntDb.vouchedByNobodyKnown,
          ),
          ClaimApproval.wrongCode);
      await db.holdClaim('owner', 'third', 's3', 'DDDDDDDD');
      expect(
          await db.approveClaim(
            id,
            'DDDDDDDD',
            vouchedBy: FhirAntDb.vouchedByNobodyKnown,
          ),
          ClaimApproval.approved);
      expect((await row()).passwordHash, 'third');
    });

    test('nothing is held once the wait has run out', () async {
      await db.awaitOwner(
        id,
        'nobody-knows',
        's0',
        DateTime.now().subtract(const Duration(seconds: 1)),
        vouchedBy: FhirAntDb.vouchedByNobodyKnown,
      );
      expect(await db.holdClaim('owner', 'mine', 's1', 'BCDFGHJK'), isFalse);
      expect(
          await db.approveClaim(
            id,
            'BCDFGHJK',
            vouchedBy: FhirAntDb.vouchedByNobodyKnown,
          ),
          ClaimApproval.expired);
    });

    test('an account that is not waiting holds nothing', () async {
      final own = await db.createUser(
        username: 'settled',
        passwordHash: 'own',
        salt: 's',
      );
      expect(await db.holdClaim('settled', 'x', 's1', 'BCDFGHJK'), isFalse);
      expect(
          await db.approveClaim(
            own,
            'BCDFGHJK',
            vouchedBy: FhirAntDb.vouchedByNobodyKnown,
          ),
          ClaimApproval.notAwaiting);
      expect((await db.getUserById(own))!.passwordHash, 'own');
    });

    test('a new reset drops a password the owner sent before it', () async {
      await db.holdClaim('owner', 'mine', 's1', 'BCDFGHJK');
      await db.awaitOwner(
        id,
        'nobody-knows-2',
        's2',
        DateTime.now().add(const Duration(hours: 12)),
        vouchedBy: FhirAntDb.vouchedByNobodyKnown,
      );
      expect((await row()).claimSent, isFalse);
      expect(
          await db.approveClaim(
            id,
            'BCDFGHJK',
            vouchedBy: FhirAntDb.vouchedByNobodyKnown,
          ),
          ClaimApproval.nothingSent);
    });
  });
}
