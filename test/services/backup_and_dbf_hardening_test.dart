// =============================================
// GROWLOG - BackupService & RawDbfParser Hardening Regression Tests
// =============================================

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:growlog_app/config/backup_config.dart';
import 'package:growlog_app/database/database_helper.dart';
import 'package:growlog_app/services/backup_service.dart';
import 'package:growlog_app/services/raw_dbf_parser.dart';
import '../helpers/test_database_helper.dart';

Uint8List _buildHydroBuddyDbf({
  required List<Map<String, String>> rows,
  List<bool>? deletedFlags,
}) {
  // Exact HydroBuddy field widths (total = 661 bytes + 1 delete byte + 19 padding bytes = 681 bytes)
  const fieldWidths = <String, int>{
    'NAME': 80,
    'FORMULA': 80,
    'SOURCE': 119,
    'PURITY': 19,
    'N (NO3-)': 19,
    'N (NH4+)': 19,
    'P': 19,
    'K': 19,
    'MG': 19,
    'CA': 19,
    'S': 19,
    'B': 19,
    'FE': 19,
    'ZN': 19,
    'MN': 19,
    'CU': 19,
    'MO': 19,
    'NA': 19,
    'SI': 19,
    'CL': 19,
    'ISLIQUID': 19,
    'DENSITY': 19,
    'COST': 19,
    'CONCTYPE': 2,
  };

  const int headerLength = 32;
  const int recordLength = 681; // 662 active bytes + 19 reserved/padding bytes
  final totalLen = headerLength + rows.length * recordLength + 1;
  final buf = Uint8List(totalLen);
  final view = ByteData.sublistView(buf);

  buf[0] = 0x03; // dBase III
  view.setUint32(4, rows.length, Endian.little);
  view.setUint16(8, headerLength, Endian.little);
  view.setUint16(10, recordLength, Endian.little);

  for (int i = 0; i < rows.length; i++) {
    final recordStart = headerLength + i * recordLength;
    final isDeleted =
        deletedFlags != null && i < deletedFlags.length && deletedFlags[i];
    buf[recordStart] = isDeleted ? 0x2A : 0x20; // '*' or ' '

    int cursor = recordStart + 1;
    for (final entry in fieldWidths.entries) {
      final raw = rows[i][entry.key] ?? '';
      final padded = raw.padRight(entry.value, ' ');
      for (int c = 0; c < entry.value; c++) {
        buf[cursor + c] = padded.codeUnitAt(c);
      }
      cursor += entry.value;
    }
    // Fill trailing 19 padding bytes with non-space marker 'X' to prove parser skips them!
    for (int pad = cursor; pad < recordStart + recordLength; pad++) {
      buf[pad] = 0x58; // 'X'
    }
  }
  buf[totalLen - 1] = 0x1A; // EOF marker
  return buf;
}

void main() {
  late Database db;
  late Directory docsDir;
  late Directory tmpDir;
  late BackupService backupService;

  setUpAll(() {
    TestDatabaseHelper.initFfi();
  });

  setUp(() async {
    db = await TestDatabaseHelper.createTestDatabase();
    DatabaseHelper.setTestDatabase(db);
    docsDir = await Directory.systemTemp.createTemp('plantry_bkp_docs_');
    tmpDir = await Directory.systemTemp.createTemp('plantry_bkp_tmp_');
    backupService = BackupService()
      ..documentsDirectoryOverride = docsDir
      ..tempDirectoryOverride = tmpDir
      ..skipStorageCheckOverride = true;
  });

  tearDown(() async {
    await db.close();
    DatabaseHelper.setTestDatabase(null);
    if (await docsDir.exists()) {
      await docsDir.delete(recursive: true);
    }
    if (await tmpDir.exists()) {
      await tmpDir.delete(recursive: true);
    }
  });

  group('BackupService ZIP Security, Collision-Free Photos & Cross-Version Import', () {
    test(
      'exportData + importData preserves two photos with identical basenames and all table rows',
      () async {
        // Seed two photo files in distinct directories sharing the same basename 'leaf.jpg'
        final dirA = await Directory(p.join(tmpDir.path, 'srcA')).create();
        final dirB = await Directory(p.join(tmpDir.path, 'srcB')).create();
        final photoFileA = File(p.join(dirA.path, 'leaf.jpg'));
        final photoFileB = File(p.join(dirB.path, 'leaf.jpg'));
        await photoFileA.writeAsBytes([1, 2, 3, 4, 5]);
        await photoFileB.writeAsBytes([9, 8, 7, 6, 5, 4]);

        await db.insert('rooms', {'id': 1, 'name': 'Veg Room', 'archived': 0});
        await db.insert('plants', {
          'id': 1,
          'name': 'Northern Lights',
          'seed_type': 'PHOTO',
          'medium': 'ERDE',
          'phase': 'VEG',
          'room_id': 1,
          'archived': 0,
        });
        await db.insert('plant_logs', {
          'id': 1,
          'plant_id': 1,
          'day_number': 1,
          'log_date': '2026-01-01T10:00:00.000',
          'action_type': 'NOTE',
          'archived': 0,
        });
        await db.insert('photos', {
          'id': 101,
          'log_id': 1,
          'file_path': photoFileA.path,
        });
        await db.insert('photos', {
          'id': 102,
          'log_id': 1,
          'file_path': photoFileB.path,
        });
        await db.insert('fertilizers', {'id': 1, 'name': 'Grow A'});
        await db.insert('fertilizer_sets', {'id': 1, 'name': 'Starter Set'});
        await db.insert('fertilizer_set_items', {
          'id': 1,
          'set_id': 1,
          'fertilizer_id': 1,
          'amount': 2.5,
        });

        final zipPath = await backupService.exportData(db: db);
        expect(await File(zipPath).exists(), isTrue);

        // Wipe DB completely to verify clean restore
        await db.execute('PRAGMA foreign_keys = OFF');
        for (final t in [
          'fertilizer_set_items',
          'fertilizer_sets',
          'photos',
          'plant_logs',
          'plants',
          'fertilizers',
          'rooms',
        ]) {
          await db.delete(t);
        }
        await db.execute('PRAGMA foreign_keys = ON');

        await backupService.importData(zipPath);

        final restoredPhotos = await db.query('photos', orderBy: 'id ASC');
        expect(restoredPhotos.length, equals(2));
        final restoredPathA = restoredPhotos[0]['file_path'] as String;
        final restoredPathB = restoredPhotos[1]['file_path'] as String;
        expect(restoredPathA, isNot(equals(restoredPathB)));
        expect(
          await File(restoredPathA).readAsBytes(),
          equals([1, 2, 3, 4, 5]),
        );
        expect(
          await File(restoredPathB).readAsBytes(),
          equals([9, 8, 7, 6, 5, 4]),
        );

        final restoredSets = await db.query('fertilizer_set_items');
        expect(restoredSets.length, equals(1));
      },
    );

    test(
      'importData rejects Zip-Slip path traversal archive with SecurityException',
      () async {
        final archive = Archive();
        final payload = utf8.encode('malicious');
        archive.addFile(ArchiveFile('../escaped.txt', payload.length, payload));

        final maliciousZip = p.join(tmpDir.path, 'zipslip.zip');
        await File(maliciousZip).writeAsBytes(ZipEncoder().encode(archive));

        await expectLater(
          backupService.importData(maliciousZip),
          throwsA(isA<SecurityException>()),
        );
        expect(
          await File(p.join(tmpDir.path, 'escaped.txt')).exists(),
          isFalse,
        );
      },
    );

    test(
      'importData rejects backup created by a newer incompatible db_version',
      () async {
        final archive = Archive();
        final dataBytes = utf8.encode(
          jsonEncode({
            'version': BackupConfig.backupVersion,
            'data': {
              'rooms': <Map<String, dynamic>>[],
              'grows': <Map<String, dynamic>>[],
              'plants': <Map<String, dynamic>>[],
              'plant_logs': <Map<String, dynamic>>[],
              'fertilizers': <Map<String, dynamic>>[],
              'harvests': <Map<String, dynamic>>[],
            },
          }),
        );
        final metaBytes = utf8.encode(
          jsonEncode({'db_version': DatabaseHelper.currentDbVersion + 10}),
        );
        archive.addFile(ArchiveFile('data.json', dataBytes.length, dataBytes));
        archive.addFile(
          ArchiveFile('backup_metadata.json', metaBytes.length, metaBytes),
        );

        final futureZip = p.join(tmpDir.path, 'future.zip');
        await File(futureZip).writeAsBytes(ZipEncoder().encode(archive));

        await expectLater(
          backupService.importData(futureZip),
          throwsA(
            predicate(
              (Object e) =>
                  e.toString().contains('newer Plantry database schema'),
            ),
          ),
        );
      },
    );

    test(
      'importData supports standalone emergency .json export and filters unknown legacy columns',
      () async {
        final emergencyJson = File(
          p.join(tmpDir.path, 'emergency_export.json'),
        );
        await emergencyJson.writeAsString(
          jsonEncode({
            'version': BackupConfig.backupVersion,
            'exportDate': '2026-02-01T00:00:00.000',
            'data': {
              'rooms': [
                {
                  'id': 7,
                  'name': 'Recovered Room',
                  'archived': 0,
                  'legacy_removed_column': 'ignored_safely',
                },
              ],
              'grows': <Map<String, dynamic>>[],
              'plants': <Map<String, dynamic>>[],
              'plant_logs': <Map<String, dynamic>>[],
              'fertilizers': <Map<String, dynamic>>[],
              'harvests': <Map<String, dynamic>>[],
            },
          }),
        );

        final info = await backupService.getBackupInfo(emergencyJson.path);
        expect(info['totalRooms'], equals(1));

        await backupService.importData(emergencyJson.path);
        final rooms = await db.query('rooms', where: 'id = 7');
        expect(rooms.length, equals(1));
        expect(rooms.first['name'], equals('Recovered Room'));
      },
    );
  });

  group('RawDbfParser 681-Byte Record Alignment & Bounds Safety', () {
    test(
      'parseBytes advances by full 681-byte recordLength so records 1..N never drift by 19 bytes',
      () {
        final dbfBytes = _buildHydroBuddyDbf(
          rows: [
            {
              'NAME': 'Calcium Nitrate',
              'FORMULA': 'Ca(NO3)2',
              'N (NO3-)': '15.5',
              'CA': '19.0',
            },
            {'NAME': 'Deleted Ghost Salt', 'FORMULA': 'NaCl'},
            {
              'NAME': 'Monopotassium Phosphate',
              'FORMULA': 'KH2PO4',
              'P': '22.76',
              'K': '28.73',
            },
            {
              'NAME': 'Magnesium Sulfate',
              'FORMULA': 'MgSO4*7H2O',
              'MG': '9.86',
              'S': '13.01',
            },
          ],
          deletedFlags: [false, true, false, false],
        );

        final parsed = RawDbfParser.parseBytes(dbfBytes);
        expect(parsed.length, equals(3));

        expect(parsed[0]['NAME'], equals('Calcium Nitrate'));
        expect(parsed[0]['CA'], equals('19.0'));

        expect(parsed[1]['NAME'], equals('Monopotassium Phosphate'));
        expect(parsed[1]['FORMULA'], equals('KH2PO4'));
        expect(parsed[1]['P'], equals('22.76'));
        expect(parsed[1]['K'], equals('28.73'));

        expect(parsed[2]['NAME'], equals('Magnesium Sulfate'));
        expect(parsed[2]['FORMULA'], equals('MgSO4*7H2O'));
        expect(parsed[2]['MG'], equals('9.86'));
        expect(parsed[2]['S'], equals('13.01'));
      },
    );

    test(
      'parseBytes throws FormatException on truncated header (<32 bytes)',
      () {
        expect(
          () => RawDbfParser.parseBytes(Uint8List(16)),
          throwsA(isA<FormatException>()),
        );
      },
    );
  });
}
