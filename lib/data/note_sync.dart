import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/note.dart';
import '../services/backup_folder.dart';
import 'app_state.dart';
import 'notes_db.dart';

/// Format of a note's file. Not [backupFormat], so that earlier versions of
/// the app do not list every note as a backup.
const noteFormat = 'voice-notes-note';

/// The file holding the tags, folders, dictionary and templates.
const sharedFileName = 'voice-notes-shared.json';

String noteFileName(String uid) => 'note-$uid.json';

/// Whether [name] is one of the files [NoteSync] writes.
bool isSyncFile(String name) =>
    name == sharedFileName ||
    (name.startsWith('note-') && name.endsWith('.json'));

/// What this phone last knew about one file in the folder.
class _Seen {
  /// When the folder said the file changed, when it was last read or written.
  int modified;

  /// When the note in the file was changed or deleted.
  int stamp;

  /// Hash of this phone's copy when it last agreed with the file.
  String hash;

  /// The file is a delete marker.
  bool marker;

  _Seen(this.modified, this.stamp, this.hash, {this.marker = false});
}

/// This phone's copy of a note, or of its deletion, as a file.
class _Local {
  final int stamp;
  final String text;
  final bool marker;
  _Local(this.stamp, this.text, {this.marker = false});
  String get hash => _hash(text);
}

String _hash(String s) => sha1.convert(utf8.encode(s)).toString();

/// Two-way sync through a folder holding one file per note. A deleted note's
/// file becomes a delete marker, removed after [NotesDb.deletionMemory].
/// The newer change to a note wins.
class NoteSync {
  final AppState state;
  final SyncFolder folder;

  /// The account synced with; what was seen is forgotten when it changes.
  final String account;

  /// This phone's own backup file from earlier versions, not to be read back.
  final String ownBackup;

  NoteSync(this.state, this.folder,
      {required this.account, required this.ownBackup});

  /// Kept per device id, so a new phone restored from this one's Android
  /// backup starts afresh.
  String get _key => 'noteSync:$ownBackup';

  final _seen = <String, _Seen>{};
  final _removedAudio = <String>[];
  var _changed = false;

  Future<void> _load(SharedPreferences prefs) async {
    final saved = prefs.getString(_key);
    if (saved == null) return;
    final j = jsonDecode(saved) as Map;
    if (j['account'] != account) return;
    for (final e in (j['files'] as Map).entries) {
      final v = e.value as List;
      _seen[e.key as String] = _Seen(v[0] as int, v[1] as int, v[2] as String,
          marker: v[3] == true);
    }
  }

  Future<void> _save(SharedPreferences prefs) => prefs.setString(
      _key,
      jsonEncode({
        'account': account,
        'files': {
          for (final e in _seen.entries)
            e.key: [
              e.value.modified,
              e.value.stamp,
              e.value.hash,
              e.value.marker,
            ],
        },
      }));

  /// Brings in what changed in the folder, then writes what changed here.
  Future<void> run() async {
    final prefs = await SharedPreferences.getInstance();
    await _load(prefs);
    try {
      final remote = {
        for (final e in await folder.list())
          e.name: e.modified.millisecondsSinceEpoch,
      };
      _seen.removeWhere((name, _) => !remote.containsKey(name));
      await _syncNotes(remote);
      await _importOldBackups(remote);
      await _syncShared(remote);
    } finally {
      await _save(prefs);
      if (_changed) await state.synced(_removedAudio);
    }
  }

  /// Every note and remembered deletion here, by file name. Notes still being
  /// transcribed are in [busy] and not listed: another phone would take them
  /// for interrupted.
  Future<(Map<String, _Local>, Set<String>)> _local() async {
    final db = await state.db.export();
    List<Map<String, Object?>> rows(String t) =>
        (db[t] as List).cast<Map<String, Object?>>();

    final folders = {for (final f in rows('folders')) f['id']: f['name']};
    final tags = {for (final t in rows('tags')) t['id']: t};
    final segments = <Object?, List<Map<String, Object?>>>{};
    for (final s in rows('segments')) {
      segments.putIfAbsent(s['note_id'], () => []).add(s);
    }
    final links = <Object?, List<Object?>>{};
    for (final l in rows('note_tags')) {
      links.putIfAbsent(l['note_id'], () => []).add(l['tag_id']);
    }

    String file(String uid, Map<String, Object?> content) => jsonEncode({
          'format': noteFormat,
          'uid': uid,
          'notes': {'version': db['version'], ...content},
        });

    final out = <String, _Local>{};
    final busy = <String>{};
    final cutoff = DateTime.now()
        .subtract(NotesDb.deletionMemory)
        .millisecondsSinceEpoch;
    for (final d in rows('deleted_notes')) {
      final uid = d['uid'] as String;
      final at = d['deleted_at'] as int;
      if (at < cutoff) continue;
      out[noteFileName(uid)] =
          _Local(at, file(uid, {'deleted_notes': [d]}), marker: true);
    }
    for (final n in rows('notes')) {
      final uid = n['uid'] as String?;
      if (uid == null || uid.isEmpty) continue;
      final segs = [...?segments[n['id']]]..sort(
          (a, b) => (a['position'] as int).compareTo(b['position'] as int));
      if (segs.any((s) => s['status'] == NoteStatus.processing.name)) {
        busy.add(noteFileName(uid));
        continue;
      }
      // Ids and recording paths differ between phones, so they are left out.
      final mine = [
        for (final id in links[n['id']] ?? const [])
          if (tags[id] != null) tags[id]!,
      ]..sort((a, b) => '${a['name']}'.compareTo('${b['name']}'));
      final folderName = folders[n['folder_id']];
      out[noteFileName(uid)] = _Local(
        (n['updated_at'] as int?) ?? (n['created_at'] as int),
        file(uid, {
          'notes': [
            {
              ...n,
              'id': 1,
              'audio_path': '',
              'folder_id': folderName == null ? null : 1,
            }
          ],
          'segments': [
            for (final s in segs)
              {...s, 'id': null, 'note_id': 1, 'audio_path': ''},
          ],
          'folders': [
            if (folderName != null) {'id': 1, 'name': folderName},
          ],
          'tags': [
            for (var i = 0; i < mine.length; i++) {...mine[i], 'id': i + 1},
          ],
          'note_tags': [
            for (var i = 0; i < mine.length; i++)
              {'note_id': 1, 'tag_id': i + 1},
          ],
        }),
      );
    }
    return (out, busy);
  }

  static int _stampOf(Map<String, Object?> notes) {
    final deleted = notes['deleted_notes'] as List?;
    if (deleted != null) return (deleted.first as Map)['deleted_at'] as int;
    final n = (notes['notes'] as List).first as Map;
    return (n['updated_at'] as int?) ?? (n['created_at'] as int);
  }

  Future<void> _syncNotes(Map<String, int> remote) async {
    final (_, busy) = await _local();
    // Files that changed but could not be read: nothing is written over them.
    final unread = <String>{};
    final read = <String>{};
    for (final e in remote.entries) {
      final name = e.key;
      if (!isSyncFile(name) || name == sharedFileName) continue;
      if (busy.contains(name) || _seen[name]?.modified == e.value) continue;
      try {
        final data = jsonDecode(await folder.read(name));
        if (data is! Map || data['format'] != noteFormat) {
          throw const FormatException('not a note');
        }
        final notes = Map<String, Object?>.from(data['notes'] as Map);
        final result = await state.db.import(notes, sync: true);
        _removedAudio.addAll(result.removedAudio);
        if (result.changed > 0) _changed = true;
        _seen[name] = _Seen(e.value, _stampOf(notes), '',
            marker: notes['deleted_notes'] != null);
        read.add(name);
      } catch (err) {
        debugPrint('Could not sync $name: $err');
        unread.add(name);
      }
    }

    final (local, stillBusy) = await _local();
    for (final name in read) {
      _seen[name]!.hash = local[name]?.hash ?? '';
    }
    for (final e in local.entries) {
      final name = e.key;
      if (unread.contains(name) || stillBusy.contains(name)) continue;
      final here = e.value;
      final seen = _seen[name];
      // Missing there, newer here, or changed here without a new time.
      final send = seen == null ||
          here.stamp > seen.stamp ||
          (here.stamp == seen.stamp && here.hash != seen.hash);
      if (!send) continue;
      final at = await folder.put(name, here.text);
      _seen[name] = _Seen(at.millisecondsSinceEpoch, here.stamp, here.hash,
          marker: here.marker);
    }

    // Delete markers that have been there long enough.
    final cutoff = DateTime.now()
        .subtract(NotesDb.deletionMemory)
        .millisecondsSinceEpoch;
    for (final name in remote.keys) {
      final seen = _seen[name];
      if (seen == null || !seen.marker || seen.stamp >= cutoff) continue;
      if (local.containsKey(name)) continue;
      await folder.remove(name);
      _seen.remove(name);
    }
  }

  /// Phones on an earlier version still write one backup file each. Take what
  /// is new in them, unless they are older than deletions are remembered.
  Future<void> _importOldBackups(Map<String, int> remote) async {
    final cutoff = DateTime.now()
        .subtract(NotesDb.deletionMemory)
        .millisecondsSinceEpoch;
    for (final e in remote.entries) {
      final name = e.key;
      if (!name.endsWith('.json') || isSyncFile(name) || name == ownBackup) {
        continue;
      }
      if (e.value < cutoff || _seen[name]?.modified == e.value) continue;
      try {
        final data = jsonDecode(await folder.read(name));
        if (data is! Map || data['format'] != backupFormat) continue;
        final r = await state.restore(Map<String, Object?>.from(data),
            sync: true);
        _seen[name] = _Seen(e.value, 0, '');
        // These notes get their own files on the next sync.
        if (r.changed > 0) _changed = true;
      } catch (err) {
        debugPrint('Could not import $name: $err');
      }
    }
  }

  Future<String> _shared() async {
    final db = await state.db.export();
    List<Map<String, Object?>> byName(String t) =>
        [...(db[t] as List).cast<Map<String, Object?>>()]
          ..sort((a, b) => '${a['name']}'.compareTo('${b['name']}'));
    final b = await state.backup();
    final tags = byName('tags');
    final folders = byName('folders');
    return jsonEncode({
      'format': noteFormat,
      'notes': {
        'version': db['version'],
        'tags': [
          for (var i = 0; i < tags.length; i++) {...tags[i], 'id': i + 1},
        ],
        'folders': [
          for (var i = 0; i < folders.length; i++)
            {...folders[i], 'id': i + 1},
        ],
      },
      'dictionary': b['dictionary'],
      'templates': b['templates'],
    });
  }

  /// Adds what the shared file has, and writes it when something was added
  /// here. Removing a tag, word or template is not synced.
  Future<void> _syncShared(Map<String, int> remote) async {
    final at = remote[sharedFileName];
    final seen = _seen[sharedFileName];
    final before = _hash(await _shared());
    final dirty = seen == null || seen.hash != before;
    String? theirs;
    if (at != null && seen?.modified != at) {
      try {
        theirs = await folder.read(sharedFileName);
        final data = Map<String, Object?>.from(jsonDecode(theirs) as Map);
        await state.restore({...data, 'format': backupFormat}, sync: true);
      } catch (err) {
        debugPrint('Could not sync $sharedFileName: $err');
        return;
      }
    }
    final mine = await _shared();
    final send = at == null || (dirty && mine != theirs);
    if (send) {
      final written = await folder.put(sharedFileName, mine);
      _seen[sharedFileName] =
          _Seen(written.millisecondsSinceEpoch, 0, _hash(mine));
    } else {
      _seen[sharedFileName] = _Seen(at, 0, _hash(mine));
    }
  }
}
