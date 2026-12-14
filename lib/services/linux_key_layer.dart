import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:path/path.dart' as p;
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/backup_exclusion.dart';
import 'conversation_key.dart';
import 'hive_database.dart';

/// Where the conversation key lives on Linux.
enum LinuxKeyLayer { secretService, keyFile }

/// Result of looking for org.freedesktop.secrets on the session bus.
/// [unknown] is never treated as [absent].
enum SecretServiceProbe { present, absent, unknown }

/// Preference recording the layer chosen on first launch; never switched.
const kLinuxKeyLayerPref = 'linux_key_layer';

/// Preference set once the weaker-protection dialog has been shown.
const kLinuxKeyfileNoticeShownPref = 'linux_keyfile_notice_shown';

const _secretsBusName = 'org.freedesktop.secrets';
const _probeTimeout = Duration(seconds: 5);

/// Layer used on this launch (null until [selectLinuxKeyLayer] has run).
LinuxKeyLayer? activeLinuxKeyLayer;

Future<SecretServiceProbe> probeSecretService() async {
  final address = Platform.environment['DBUS_SESSION_BUS_ADDRESS'];
  if (address == null || address.isEmpty) return SecretServiceProbe.absent;

  // A unix:path= address whose socket doesn't exist means no bus is running.
  final match = RegExp(r'unix:path=([^,;]+)').firstMatch(address);
  if (match != null && !File(match.group(1)!).existsSync()) {
    return SecretServiceProbe.absent;
  }

  final client = DBusClient.session();
  try {
    final reply = await client
        .callMethod(
          destination: 'org.freedesktop.DBus',
          path: DBusObjectPath('/org/freedesktop/DBus'),
          interface: 'org.freedesktop.DBus',
          name: 'NameHasOwner',
          values: [DBusString(_secretsBusName)],
          replySignature: DBusSignature('b'),
        )
        .timeout(_probeTimeout);
    return (reply.returnValues.first as DBusBoolean).value
        ? SecretServiceProbe.present
        : SecretServiceProbe.absent;
  } catch (_) {
    return SecretServiceProbe.unknown;
  } finally {
    try {
      await client.close();
    } catch (_) {}
  }
}

/// Picks the layer once per launch. Call after the preferences box is open.
Future<LinuxKeyLayer> selectLinuxKeyLayer() async {
  final existing = activeLinuxKeyLayer;
  if (existing != null) return existing;

  final recorded = HiveDatabase.preferenceBox.get(kLinuxKeyLayerPref);
  if (recorded != null &&
      recorded != LinuxKeyLayer.secretService.name &&
      recorded != LinuxKeyLayer.keyFile.name) {
    throw ConversationKeyException(
        'Unrecognised key storage layer "$recorded" in preferences.');
  }

  // A recorded keyFile choice is final; don't probe or move to the keyring.
  if (recorded == LinuxKeyLayer.keyFile.name) {
    return activeLinuxKeyLayer = LinuxKeyLayer.keyFile;
  }

  final probe = await probeSecretService();
  if (recorded == LinuxKeyLayer.secretService.name) {
    if (probe != SecretServiceProbe.present) {
      throw ConversationKeyException(
          'The system keyring (Secret Service) is not reachable '
          '(${probe.name}). Unlock or start it and try again.');
    }
    return activeLinuxKeyLayer = LinuxKeyLayer.secretService;
  }

  switch (probe) {
    case SecretServiceProbe.present:
      await HiveDatabase.preferenceBox
          .put(kLinuxKeyLayerPref, LinuxKeyLayer.secretService.name);
      return activeLinuxKeyLayer = LinuxKeyLayer.secretService;
    case SecretServiceProbe.absent:
      await HiveDatabase.preferenceBox
          .put(kLinuxKeyLayerPref, LinuxKeyLayer.keyFile.name);
      return activeLinuxKeyLayer = LinuxKeyLayer.keyFile;
    case SecretServiceProbe.unknown:
      throw const ConversationKeyException(
          'Could not determine whether the system keyring is available.');
  }
}

// ---- Layer 3: key file (base64 text of 32 bytes) ----

Future<File> _keyFile() async {
  final dir = await getApplicationSupportDirectory();
  return File(p.join(dir.path, kLinuxKeyFilename));
}

/// Returns the 32-byte key from the key file, or null if the file is missing.
/// Any other content throws; the file is never overwritten.
Future<List<int>?> readLinuxKeyFile() async {
  final file = await _keyFile();
  if (!file.existsSync()) return null;
  final List<int> key;
  try {
    key = base64.decode(await file.readAsString());
  } on FormatException {
    throw const ConversationKeyException(
        'Conversation key file is not valid base64.');
  }
  if (key.length != 32) {
    throw ConversationKeyException(
        'Conversation key file holds ${key.length} bytes, expected 32.');
  }
  return key;
}

/// Creates the key file (mode 0600 before any content is written) holding
/// [key]. Only call when the file is missing. A file created here that fails
/// any check is removed again and the error thrown.
Future<void> createLinuxKeyFile(List<int> key) async {
  final file = await _keyFile();
  final encoded = base64.encode(key);
  var created = false;
  try {
    await file.parent.create(recursive: true);
    // Exclusive create: fails rather than touching an existing file.
    await file.create(exclusive: true);
    created = true;

    final chmod = await Process.run('chmod', ['600', file.path]);
    if (chmod.exitCode != 0) {
      throw const ConversationKeyException(
          'Could not restrict permissions on the conversation key file.');
    }
    if (!_isOwnerOnly(file)) {
      throw const ConversationKeyException(
          'Conversation key file permissions are not 0600.');
    }

    final sink = file.openWrite();
    sink.write(encoded);
    await sink.flush();
    await sink.close();

    if (await file.readAsString() != encoded) {
      throw const ConversationKeyException(
          'Conversation key file could not be verified after writing it.');
    }
    if (!_isOwnerOnly(file)) {
      throw const ConversationKeyException(
          'Conversation key file permissions are not 0600.');
    }
  } catch (e) {
    if (created) {
      try {
        file.deleteSync();
      } catch (_) {}
    }
    if (e is ConversationKeyException) rethrow;
    throw ConversationKeyException(
        'Could not create the conversation key file: $e');
  }
}

bool _isOwnerOnly(File file) =>
    FileStat.statSync(file.path).mode & 0x1FF == 0x180;

const kLinuxKeyStatusFilename = 'linux_key_status.txt';

/// Records which layer was used and where the key came from, for release
/// builds where debugPrint is stripped. [keySource] is "read", "generated" or
/// "failed". Linux only; never writes key material; never throws.
Future<void> writeLinuxKeyStatus(String layer, String keySource,
    {Object? error}) async {
  if (kIsWeb || !Platform.isLinux) return;
  debugPrint('[LINUX-KEY] layer=$layer key_source=$keySource');
  try {
    final version = (await PackageInfo.fromPlatform()).version;
    final dir = await getApplicationSupportDirectory();
    await File(p.join(dir.path, kLinuxKeyStatusFilename)).writeAsString(
      'layer=$layer\n'
      'key_source=$keySource\n'
      'time=${DateTime.now().toUtc().toIso8601String()}\n'
      'app_version=$version\n'
      '${error == null ? '' : 'error=${error.runtimeType}: ${_oneLine(error)}\n'}',
    );
  } catch (e) {
    debugPrint('⚠️ Could not write Linux key status: $e');
  }
}

String _oneLine(Object error) {
  final text = error.toString().replaceAll(RegExp(r'\s+'), ' ');
  return text.length > 300 ? text.substring(0, 300) : text;
}
