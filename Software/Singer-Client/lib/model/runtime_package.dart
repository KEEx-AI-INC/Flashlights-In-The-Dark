import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

const String kReleaseCapability = 'release-v36-rehearsal-1';

Object? _canonicalValue(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return <String, Object?>{
      for (final key in keys) key: _canonicalValue(value[key]),
    };
  }
  if (value is List) return value.map(_canonicalValue).toList();
  return value;
}

String runtimePackageHash(Map<String, dynamic> json) {
  final content = Map<String, dynamic>.from(json)..remove('showHash');
  return sha256
      .convert(utf8.encode(jsonEncode(_canonicalValue(content))))
      .toString();
}

String runtimePackageSourceHash(String source, String declaredHash) {
  final canonical = source.trimRight();
  final field = ',"showHash":"$declaredHash"';
  if (field.allMatches(canonical).length != 1) {
    throw const FormatException(
      'The package must contain one canonical showHash field.',
    );
  }
  // Hash generator bytes directly; JSON float formatting differs between languages.
  return sha256
      .convert(utf8.encode(canonical.replaceFirst(field, '')))
      .toString();
}

/// Immutable package identity verified before any remote performance cue.
class RuntimePackage {
  RuntimePackage._(
    this.json,
    this.showHash,
    this.requiredAudioAssets,
    this.audioAssetHashes,
  );

  final Map<String, dynamic> json;
  final String showHash;
  final List<String> requiredAudioAssets;
  final Map<String, String> audioAssetHashes;
  bool get runtimeReady => json['runtimeReady'] == true;
  String get profileId => json['profileId'] as String? ?? '';

  factory RuntimePackage.fromJson(Map<String, dynamic> json, {String? source}) {
    if (json['releaseCapability'] != kReleaseCapability) {
      throw const FormatException(
        'This show package is not the V36 rehearsal release.',
      );
    }
    final hash = json['showHash'];
    if (hash is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash) ||
        (source == null
                ? runtimePackageHash(json)
                : runtimePackageSourceHash(source, hash)) !=
            hash) {
      throw const FormatException('Show package checksum does not match.');
    }
    final required = (json['requiredAudioAssets'] as List?)?.cast<String>();
    final hashes = (json['audioAssetHashes'] as Map?)?.cast<String, String>();
    if (required == null ||
        hashes == null ||
        required.toSet().length != required.length ||
        (json['runtimeReady'] == true &&
            required.any(
              (key) => !RegExp(r'^[0-9a-f]{64}$').hasMatch(hashes[key] ?? ''),
            ))) {
      throw const FormatException(
        'Show package audio inventory is incomplete.',
      );
    }
    return RuntimePackage._(
      Map.unmodifiable(json),
      hash,
      List.unmodifiable(required),
      Map.unmodifiable(hashes),
    );
  }

  static Future<RuntimePackage> load() async {
    final raw = await rootBundle.loadString('assets/event_recipes.json');
    return RuntimePackage.fromJson(
      jsonDecode(raw) as Map<String, dynamic>,
      source: raw,
    );
  }
}

class PreparationState {
  const PreparationState({
    this.status = 'preparing',
    this.showHash = '',
    this.eventId = -1,
    this.epoch = 0,
    this.issue,
    this.audioRoute = 'unavailable',
    this.outputVolume = 0,
    this.outputReady = false,
    this.torchAvailable = false,
    this.cameraPermission = false,
  });

  final String status;
  final String showHash;
  final int eventId;
  final int epoch;
  final String? issue;
  final String audioRoute;
  final double outputVolume;
  final bool outputReady;
  final bool torchAvailable;
  final bool cameraPermission;
}
