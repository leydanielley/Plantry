// =============================================
// GROWLOG - Raw DBF Parser (Manual Binary Reading)
// =============================================

import 'dart:io';
import 'dart:typed_data';
import 'package:growlog_app/utils/app_logger.dart';

class RawDbfParser {
  /// Maximum allowed DBF file size (50 MB) to prevent OOM on malformed inputs.
  static const int maxFileSizeBytes = 50 * 1024 * 1024;

  /// Minimum valid dBase header size (32 bytes).
  static const int minHeaderBytes = 32;

  /// Parse DBF file manually by reading bytes
  static Future<List<Map<String, String>>> parse(File file) async {
    try {
      final statLength = await file.length();
      if (statLength > maxFileSizeBytes) {
        throw FormatException(
          'DBF file exceeds maximum supported size (${statLength ~/ (1024 * 1024)} MB > 50 MB)',
        );
      }

      final bytes = await file.readAsBytes();
      return parseBytes(bytes);
    } catch (e) {
      AppLogger.error('RawDbfParser', 'Error parsing DBF', e);
      rethrow;
    }
  }

  /// Parse DBF directly from byte buffer (facilitates unit testing & memory safety).
  static List<Map<String, String>> parseBytes(Uint8List bytes) {
    AppLogger.info('RawDbfParser', 'Read ${bytes.length} bytes from DBF');

    if (bytes.length < minHeaderBytes) {
      throw FormatException(
        'Invalid DBF file: header too short (${bytes.length} < $minHeaderBytes bytes)',
      );
    }

    // Use sublistView so non-zero byte offsets on sliced Uint8Lists are respected.
    final headerView = ByteData.sublistView(bytes);
    final recordCount = headerView.getUint32(4, Endian.little);
    final headerLength = headerView.getUint16(8, Endian.little);
    final recordLength = headerView.getUint16(10, Endian.little);

    AppLogger.info('RawDbfParser', 'Record count: $recordCount');
    AppLogger.info('RawDbfParser', 'Record length: $recordLength');
    AppLogger.info('RawDbfParser', 'Header length: $headerLength');

    if (headerLength < minHeaderBytes || headerLength > bytes.length) {
      throw FormatException(
        'Invalid DBF header length: $headerLength (file size: ${bytes.length})',
      );
    }

    final fields = _getHydroBuddyFields();
    final int totalFieldSize = fields.fold(
      0,
      (sum, field) => sum + field.length,
    );

    if (recordLength < 1 + totalFieldSize) {
      throw FormatException(
        'Invalid HydroBuddy DBF record length: $recordLength (expected at least ${1 + totalFieldSize} bytes)',
      );
    }

    // Read records — advance strictly by recordStart + recordLength on EVERY
    // record so trailing padding/reserved bytes (e.g. 19 bytes in HydroBuddy's
    // 681-byte record) never shift subsequent records!
    final records = <Map<String, String>>[];
    int offset = headerLength;

    for (int i = 0; i < recordCount; i++) {
      if (offset >= bytes.length) break;

      final int recordStart = offset;
      final int recordEnd = recordStart + recordLength;

      final deleteFlag = bytes[recordStart];
      // 0x1A = EOF marker, 0x0D = terminator
      if (deleteFlag == 0x0D || deleteFlag == 0x1A) break;

      // 0x2A = '*' deleted record marker
      if (deleteFlag == 0x2A) {
        offset = recordEnd;
        continue;
      }

      if (recordEnd > bytes.length) {
        AppLogger.warning(
          'RawDbfParser',
          'Record $i truncated (needs $recordEnd bytes, file has ${bytes.length}) — discarding partial record',
        );
        break;
      }

      int fieldOffset = recordStart + 1;
      final record = <String, String>{};
      bool truncated = false;

      for (final field in fields) {
        if (fieldOffset + field.length > recordEnd ||
            fieldOffset + field.length > bytes.length) {
          AppLogger.warning(
            'RawDbfParser',
            'Record $i truncated at field ${field.name} — discarding partial record',
          );
          truncated = true;
          break;
        }

        final fieldBytes = bytes.sublist(
          fieldOffset,
          fieldOffset + field.length,
        );
        final value = String.fromCharCodes(fieldBytes).trim();
        record[field.name] = value;
        fieldOffset += field.length;
      }

      if (!truncated) {
        records.add(record);
        if (i < 3) {
          AppLogger.debug('RawDbfParser', 'Record $i: ${record['NAME']}');
        }
      }

      // Always advance to the exact start of the next fixed-width DBF record.
      offset = recordEnd;
    }

    AppLogger.info(
      'RawDbfParser',
      'Successfully parsed ${records.length} records',
    );
    return records;
  }

  /// Get hardcoded HydroBuddy field structure
  /// Record length is 681 bytes total (680 + 1 byte record marker)
  static List<_DbfField> _getHydroBuddyFields() {
    return [
      _DbfField(name: 'NAME', type: 'C', length: 80, decimals: 0),
      _DbfField(name: 'FORMULA', type: 'C', length: 80, decimals: 0),
      _DbfField(name: 'SOURCE', type: 'C', length: 119, decimals: 0),
      _DbfField(name: 'PURITY', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'N (NO3-)', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'N (NH4+)', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'P', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'K', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'MG', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'CA', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'S', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'B', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'FE', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'ZN', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'MN', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'CU', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'MO', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'NA', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'SI', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'CL', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'ISLIQUID', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'DENSITY', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'COST', type: 'N', length: 19, decimals: 8),
      _DbfField(name: 'CONCTYPE', type: 'C', length: 2, decimals: 0),
    ];
    // Total: 80 + 80 + 119 + (19 × 20) + 2 = 661 bytes (19 bytes padding/reserved)
  }

  // ✅ AUDIT FIX: Removed unused _parseHeader method
  // The parser uses hardcoded HydroBuddy field structure instead of dynamic parsing
  // because the proprietary DBF format doesn't follow standard dBase conventions.
  // The method was kept for reference but never called in production code.
}

class _DbfField {
  final String name;
  final String type; // C=Character, N=Numeric, L=Logical, D=Date
  final int length;
  final int decimals;

  _DbfField({
    required this.name,
    required this.type,
    required this.length,
    required this.decimals,
  });
}
