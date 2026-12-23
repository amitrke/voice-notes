import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../data/app_state.dart';
import '../data/backup_sync.dart';
import '../data/settings_store.dart';
import '../providers/ai_provider.dart';
import '../providers/voice_match.dart';
import '../services/model_store.dart';
import '../services/recorder_service.dart';
import 'dictionary_page.dart';
import 'links.dart';
import 'share_origin.dart';
import 'tags.dart';
import 'templates_ui.dart';
import 'text_size.dart';
import 'theme.dart';


/// The provider can label who is speaking.
bool _canTellSpeakers(SettingsStore s) =>
    s.active == ProviderId.gemini || s.active == ProviderId.onDevice;

/// Why "Identify speakers" cannot be turned on, or null when it can.
String? speakersBlocked(SettingsStore s) {
  if (!_canTellSpeakers(s)) {
    return '${s.active.label} can\'t tell speakers apart. Gemini and On this '
        'device can.';
  }
  if (s.active == ProviderId.onDevice &&
      !s.models.isInstalled(speakerModelsId)) {
    return 'Download the speaker models under Provider first (about 30 MB).';
  }
  return null;
}

/// What "Identify speakers" does with the transcription provider in use.
String _speakerHelp(SettingsStore s) => s.active == ProviderId.gemini
    ? 'Gemini labels who speaks each line. Timing is approximate.'
    : 'Tells voices apart on this device. Works best with a few people and '
        'little background noise.';

/// Why "Translate to English" cannot be turned on, or null when it can.
String? translateBlocked(SettingsStore s) {
  if (s.active != ProviderId.onDevice) return null;
  final id = s.offlineModel;
  final m = id == null ? null : s.models.byId(id);
  if (m == null || m.canTranslate) return null;
  return 'The ${m.label} model can\'t translate. Pick a Whisper model under '
      'Provider.';
}

/// One line saying how transcription is set up.
String transcriptionStatus(SettingsStore s) {
  if (s.active == ProviderId.onDevice) {
    final m = s.models.byId(s.offlineModel);
    return '${s.active.label} · ${m?.label ?? 'no model downloaded'}';
  }
  return '${s.active.label} · ${s.hasKey(s.active) ? 'key saved' : 'no key yet'}';
}

/// Who writes titles, summaries and clinical notes.
String writtenByStatus(SettingsStore s) {
  if (s.enrichment != null && s.enrichment != s.active) {
    return s.enrichment!.label;
  }
  return s.active.canText
      ? 'Same as transcription (${s.active.label})'
      : '${s.active.label} can\'t write text. Choose a provider.';
}

/// How many templates "Turn into…" offers.
String templatesStatus(SettingsStore s) {
  final n = s.enabledTemplates.length;
  return n == 0
      ? 'None turned on'
      : '$n ${n == 1 ? 'template' : 'templates'} under "Turn into…"';
}

/// Which providers have a key saved.
String keysStatus(SettingsStore s) {
  final saved = [
    for (final id in ProviderId.values)
      if (id.needsKey && s.hasKey(id)) id.label,
  ];
  if (saved.isEmpty) return 'No keys saved yet';
  if (saved.length == 1) return '${saved.first} saved';
  return '${saved.sublist(0, saved.length - 1).join(', ')} and '
      '${saved.last} saved';
}

/// Where the fix for a [setupProblem] is.
enum SetupFix { keys, provider, writtenBy }

/// The first thing stopping notes from being made, or null when set up.
({String message, SetupFix fix})? setupProblem(SettingsStore s) {
  if (!s.isReady(s.active)) {
    return s.active.needsKey
        ? (
            message: 'Add your ${s.active.label} key to start transcribing',
            fix: SetupFix.keys
          )
        : (
            message: 'Download an offline model to start transcribing',
            fix: SetupFix.provider
          );
  }
  if (s.autoSummary || s.clinical) {
    final t = s.textActive;
    if (!t.canText) {
      return (
        message: 'Choose who writes titles and summaries',
        fix: SetupFix.writtenBy
      );
    }
    if (!s.hasKey(t)) {
      return (
        message: 'Add your ${t.label} key for titles and summaries',
        fix: SetupFix.keys
      );
    }
  }
  return null;
}

void _open(BuildContext context, Widget page) =>
    Navigator.push(context, MaterialPageRoute(builder: (_) => page));

/// Writes a backup file and opens the share sheet to save it.
Future<void> _backUp(BuildContext context, AppState state) async {
  final messenger = ScaffoldMessenger.of(context);
  final origin = shareOrigin(context);
  try {
    final dir = await getTemporaryDirectory();
    final day = DateTime.now().toIso8601String().substring(0, 10);
    final file = File('${dir.path}/voice-notes-backup-$day.json');
    await file.writeAsString(jsonEncode(await state.backup()));
    await SharePlus.instance.share(ShareParams(
        files: [XFile(file.path, mimeType: 'application/json')],
        subject: 'Voice Notes backup $day',
        sharePositionOrigin: origin));
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('Could not back up: $e')));
  }
}

/// Picks a backup file anywhere and adds its notes to this phone.
Future<void> _restoreFile(
    ScaffoldMessengerState messenger, AppState state) async {
  final picked = await FilePicker.pickFile(type: FileType.any);
  final path = picked?.path;
  if (path == null) return;
  Object? data;
  try {
    data = jsonDecode(await File(path).readAsString());
  } catch (_) {
    data = null;
  }
  await _restoreFrom(messenger, state, data);
}

/// Lists the backups in the backup folder, from every phone, to restore one.
Future<void> _restore(BuildContext context, AppState state) async {
  final messenger = ScaffoldMessenger.of(context);
  final sync = context.read<BackupSync>();
  final found = sync.backups();
  final choice = await showModalBottomSheet<Object>(
    context: context,
    showDragHandle: true,
    builder: (sheet) => SafeArea(
      child: FutureBuilder<List<FoundBackup>>(
        future: found,
        builder: (sheet, snap) {
          final list = snap.data ?? const <FoundBackup>[];
          return ListView(
            shrinkWrap: true,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                child: Text(
                    'Restore from ${sync.info?.label ?? 'the backup folder'}',
                    style: Theme.of(sheet).textTheme.titleMedium),
              ),
              if (snap.connectionState != ConnectionState.done)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (snap.hasError)
                ListTile(
                    title: const Text('Could not read the backup folder'),
                    subtitle: Text('${snap.error}'))
              else if (list.isEmpty)
                const ListTile(
                    title: Text('No backups in this folder yet'),
                    subtitle: Text(
                        'Backups from your other phones appear here once they '
                        'use the same folder.'))
              else
                for (final b in list)
                  ListTile(
                    leading: Icon(b.mine
                        ? Icons.smartphone
                        : Icons.devices_other_outlined),
                    title:
                        Text(b.mine ? '${b.device} (this phone)' : b.device),
                    subtitle: Text(
                        '${b.notes} ${b.notes == 1 ? 'note' : 'notes'} · '
                        '${MaterialLocalizations.of(sheet).formatMediumDate(b.made)} '
                        '${TimeOfDay.fromDateTime(b.made).format(sheet)}'),
                    onTap: () => Navigator.pop(sheet, b),
                  ),
              const Divider(),
              ListTile(
                leading: const Icon(Icons.folder_open_outlined),
                title: const Text('Choose a file…'),
                subtitle: const Text('A backup saved somewhere else'),
                onTap: () => Navigator.pop(sheet, 'file'),
              ),
            ],
          );
        },
      ),
    ),
  );
  if (choice is FoundBackup) {
    await _restoreFrom(messenger, state, choice.data);
  } else if (choice == 'file') {
    await _restoreFile(messenger, state);
  }
}

/// Lets the user move backups to another folder, or back to the default.
Future<void> _chooseFolder(BuildContext context) async {
  final messenger = ScaffoldMessenger.of(context);
  final sync = context.read<BackupSync>();
  final custom = sync.info?.custom ?? false;
  final account = sync.info?.account;
  final choice = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.add_to_drive_outlined),
            title: const Text('Google Drive'),
            subtitle: Text(!sync.driveAvailable
                ? 'Not available in this version of the app yet'
                : account != null && account.isNotEmpty
                    ? 'In use, signed in as $account'
                    : account != null
                        ? 'Signed out. Tap to sign in again.'
                        : 'A Voice Notes folder in your Drive. Works on '
                            'Android and iPhone.'),
            enabled: sync.driveAvailable,
            trailing: account != null && account.isNotEmpty
                ? const Icon(Icons.check)
                : null,
            // Already in use and signed in: nothing to do.
            onTap: () => Navigator.pop(
                sheet, account != null && account.isNotEmpty ? null : 'drive'),
          ),
          if (account != null)
            ListTile(
              leading: const Icon(Icons.logout),
              title: const Text('Sign out of Google Drive'),
              subtitle: Text(
                  'Backups go to ${Platform.isIOS ? 'iCloud Drive' : 'a folder '
                      'on this phone'} again. The ones in Drive stay there.'),
              onTap: () => Navigator.pop(sheet, 'signout'),
            ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.create_new_folder_outlined),
            title: const Text('Choose a folder…'),
            subtitle: Text([
              Platform.isIOS
                  ? 'Any folder in Files, such as one in iCloud Drive'
                  : 'On this phone, or in a cloud storage app that offers '
                      'folders',
              if (account != null) 'Signs out of Google Drive.',
            ].join('. ')),
            onTap: () => Navigator.pop(sheet, 'pick'),
          ),
          if (custom && account == null)
            ListTile(
              leading: const Icon(Icons.restore),
              title: const Text('Use the default folder'),
              subtitle: Text(Platform.isIOS
                  ? 'iCloud Drive › Voice Notes'
                  : 'Documents › Voice Notes'),
              onTap: () => Navigator.pop(sheet, 'reset'),
            ),
        ],
      ),
    ),
  );
  try {
    if (choice == 'drive') {
      final on = await sync.useDrive();
      messenger.showSnackBar(SnackBar(
        duration: const Duration(seconds: 8),
        content: Text(!on
            ? 'Google Drive was not turned on. ${sync.driveProblem ?? ''}'
            : sync.error != null
                ? 'Google Drive is on, but: ${sync.error}'
                : sync.lastSaved == null
                    ? 'Signed in to Google Drive. Turn on "Sync automatically" '
                        'to sync your notes.'
                : 'Syncing with Google Drive as ${sync.info?.account}. A note '
                    'you delete is deleted on your other phones too.'),
      ));
    } else if (choice == 'signout') {
      await sync.signOutDrive();
    } else if (choice == 'pick') {
      await sync.pickFolder();
    } else if (choice == 'reset') {
      await sync.useDefaultFolder();
    }
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('$e')));
  }
}

String _backupStatus(BuildContext context, BackupSync sync, bool on) {
  if (sync.syncing) return 'Syncing with Google Drive…';
  if (sync.error != null) return sync.error!;
  if (sync.notesSync) {
    if (!on) return 'Off. Nothing is sent to or taken from Google Drive.';
    final at = sync.lastSaved;
    final last = at == null
        ? 'Not synced yet'
        : 'Synced at ${TimeOfDay.fromDateTime(at).format(context)}';
    return '$last. Your notes, tags, dictionary and templates, but not '
        'recordings or API keys. Deleting a note deletes it on your other '
        'phones.';
  }
  if (!on) return 'Off. Use "Share a backup file" to back up by hand.';
  final saved = sync.lastSaved;
  final when = saved == null
      ? 'After your next change'
      : 'Saved at ${TimeOfDay.fromDateTime(saved).format(context)}';
  return '$when. Your notes, tags, dictionary and templates; not the '
      'recordings or API keys.';
}

/// Adds the notes in [data] (a backup) to this phone and says how it went.
Future<void> _restoreFrom(
    ScaffoldMessengerState messenger, AppState state, Object? data) async {
  try {
    if (data is! Map) throw const FormatException();
    final added =
        (await state.restore(Map<String, Object?>.from(data))).added;
    messenger.showSnackBar(SnackBar(
        content: Text(added == 0
            ? 'Restored. Every note in the backup was already here.'
            : 'Restored $added ${added == 1 ? 'note' : 'notes'}. '
                'Recordings are not in backups; the text is.')));
  } on FormatException catch (e) {
    messenger.showSnackBar(SnackBar(
        content: Text(e.message.isNotEmpty
            ? e.message
            : 'This is not a Voice Notes backup.')));
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('Could not restore: $e')));
  }
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  Widget _row(BuildContext context, IconData icon, String title,
          String status, Widget page) =>
      ListTile(
        leading: Icon(icon),
        title: Text(title),
        subtitle: Text(status),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => _open(context, page),
      );

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    context.watch<ModelStore>();
    final s = state.settings;
    final problem = setupProblem(s);
    final speakersOff = speakersBlocked(s);
    final translateOff = translateBlocked(s);
    final waiting = state.suggestedTags.length;
    final tags = state.approvedTags.length;
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          if (problem != null)
            _SetupBanner(
              message: problem.message,
              onTap: () => _open(
                  context,
                  switch (problem.fix) {
                    SetupFix.keys => const _ApiKeysPage(),
                    SetupFix.provider => const _ProviderPage(),
                    SetupFix.writtenBy => const _WrittenByPage(),
                  }),
            ),
          const _Header('Transcribe'),
          Card(
            child: Column(
              children: [
                _row(context, Icons.mic_none, 'Provider',
                    transcriptionStatus(s), const _ProviderPage()),
                const Divider(),
                _SwitchRow(
                  secondary: const Icon(Icons.translate),
                  title: 'Translate to English',
                  subtitle: Text(translateOff ??
                      'Also produce an English version. One extra request '
                          'per recording.'),
                  value: translateOff == null && s.translate,
                  onChanged: translateOff != null
                      ? null
                      : (v) async {
                          await s.setTranslate(v);
                          state.refresh();
                        },
                ),
                const Divider(),
                _SwitchRow(
                  secondary: const Icon(Icons.record_voice_over_outlined),
                  title: 'Identify speakers',
                  subtitle: Text(speakersOff ?? _speakerHelp(s)),
                  value: speakersOff == null && s.identifySpeakers,
                  onChanged: speakersOff != null
                      ? null
                      : (v) async {
                          await s.setIdentifySpeakers(v);
                          state.refresh();
                        },
                ),
                const Divider(),
                _row(
                    context,
                    Icons.person_outline,
                    'Your voice',
                    s.voiceprint == null
                        ? 'Not set up'
                        : 'Set up · your lines are labelled "You"',
                    const _VoicePage()),
                const Divider(),
                ListTile(
                  leading: const Icon(Icons.spellcheck),
                  title: const Text('Custom dictionary'),
                  subtitle: Text(s.dictionary.isEmpty
                      ? 'Names and terms to get right'
                      : '${s.dictionary.entries.length} '
                          '${s.dictionary.entries.length == 1 ? 'word' : 'words'}'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    await Navigator.push(context,
                        MaterialPageRoute(builder: (_) => const DictionaryPage()));
                    state.refresh();
                  },
                ),
              ],
            ),
          ),
          const _Header('Write-up'),
          Card(
            child: Column(
              children: [
                _SwitchRow(
                  secondary: const Icon(Icons.auto_awesome_outlined),
                  title: 'Titles and summaries',
                  subtitle: const Text('Names and summarises each note.'),
                  value: s.autoSummary,
                  onChanged: (v) async {
                    await s.setAutoSummary(v);
                    state.refresh();
                  },
                ),
                const Divider(),
                _row(context, Icons.edit_note, 'Written by', writtenByStatus(s),
                    const _WrittenByPage()),
                const Divider(),
                _row(
                    context,
                    Icons.sell_outlined,
                    'Tags',
                    waiting > 0
                        ? '$waiting waiting for approval'
                        : '$tags ${tags == 1 ? 'tag' : 'tags'}, picked '
                            'automatically when a note is summarised',
                    const TagsPage()),
                const Divider(),
                _row(context, Icons.auto_fix_high, 'Templates',
                    templatesStatus(s), const TemplatesPage()),
              ],
            ),
          ),
          const _Header('Recordings and display'),
          Card(
            child: Column(
              children: [
                _SwitchRow(
                  secondary: const Icon(Icons.delete_outline),
                  title: 'Delete audio after transcribing',
                  subtitle: const Text(
                      'Keeps the text and removes the recording. Saves space; '
                      'you can no longer play it back or transcribe it again.'),
                  value: s.deleteAudioAfter,
                  onChanged: (v) async {
                    await s.setDeleteAudioAfter(v);
                    state.refresh();
                  },
                ),
                const Divider(),
                const ListTile(
                  leading: Icon(Icons.format_size),
                  title: Text('Text size'),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: TextSizeControl(
                    value: state.textScale,
                    onChanged: state.setTextScale,
                  ),
                ),
              ],
            ),
          ),
          const _Header('Accounts and backup'),
          Card(
            child: Column(
              children: [
                _row(context, Icons.key_outlined, 'API keys', keysStatus(s),
                    const _ApiKeysPage()),
                const Divider(),
                Builder(builder: (tile) {
                  final sync = tile.watch<BackupSync>();
                  final info = sync.info;
                  return Column(
                    children: [
                      _SwitchRow(
                        secondary: const Icon(Icons.cloud_sync_outlined),
                        title: sync.notesSync
                            ? 'Sync automatically'
                            : 'Back up automatically',
                        subtitle:
                            Text(_backupStatus(tile, sync, s.autoBackup)),
                        value: s.autoBackup,
                        onChanged: (v) async {
                          await sync.setAuto(v);
                          state.refresh();
                        },
                      ),
                      if (info != null && info.syncs && !info.onDrive) ...[
                        const Divider(),
                        _SwitchRow(
                          secondary: const Icon(Icons.sync_alt),
                          title:
                              'Import notes from other phones',
                          subtitle: const Text(
                              'Adds notes made on your other phones, takes '
                              'the newer copy of a note you edited on both, '
                              'and removes notes you deleted on them.'),
                          value: s.autoImport,
                          onChanged: (v) async {
                            await sync.setAutoImport(v);
                            state.refresh();
                          },
                        ),
                      ],
                      const Divider(),
                      ListTile(
                        leading: const Icon(Icons.folder_outlined),
                        // Beside the title, not the whole row, so that the
                        // text below gets the full width.
                        title: _TitleLine(
                          'Backup folder',
                          sync.connecting
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child:
                                      CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(Icons.chevron_right),
                        ),
                        subtitle: Text([
                          info?.label ?? '…',
                          if (sync.connecting) 'Connecting to Google Drive…',
                          if (sync.driveProblem != null)
                            'Google Drive is not on. ${sync.driveProblem} '
                                'Backups still go to the folder above.',
                          if (info != null && info.onDrive)
                            info.account!.isEmpty
                                ? 'Tap to sign in to Google again.'
                                : 'Signed in as ${info.account}.'
                          else if (info != null && !info.syncs)
                            Platform.isIOS
                                ? 'Choose a folder in iCloud Drive to reach '
                                    'your other devices.'
                                : 'To reach your other devices, choose a '
                                    'folder in a cloud storage app. Android '
                                    'also keeps your notes in its own backup '
                                    'to Google.',
                        ].join('\n')),
                        onTap:
                            sync.connecting ? null : () => _chooseFolder(tile),
                      ),
                    ],
                  );
                }),
                const Divider(),
                ListTile(
                  leading: const Icon(Icons.settings_backup_restore),
                  title: const Text('Restore'),
                  subtitle: Text(context.watch<BackupSync>().notesSync
                      ? 'Notes sync through Google Drive on their own. This '
                          'restores an older backup file.'
                      : 'Adds the notes from a backup to the ones on this '
                          'phone.'),
                  onTap: () => _restore(context, state),
                ),
                const Divider(),
                Builder(
                  builder: (tile) => ListTile(
                    leading: const Icon(Icons.ios_share),
                    title: const Text('Share a backup file'),
                    subtitle: const Text('Send a copy anywhere: Google Drive, '
                        'email or another app.'),
                    onTap: () => _backUp(tile, state),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 24, 4, 0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.lock_outline,
                    size: 18,
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Your API keys are stored in this device\'s secure storage and '
                    'are only sent to the provider you choose. Audio is uploaded to '
                    'that provider for transcription; nothing goes to any other server. '
                    'With "On this device", audio never leaves your phone. Your '
                    'phone\'s own backup to your Google or Apple account includes '
                    'your notes; your voiceprint is never backed up.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        height: 1.5),
                  ),
                ),
              ],
            ),
          ),
          const _Version(),
        ],
      ),
    );
  }
}

/// A row's title with [end] after it.
class _TitleLine extends StatelessWidget {
  final String title;
  final Widget end;
  const _TitleLine(this.title, this.end);

  @override
  Widget build(BuildContext context) => Row(
        children: [
          Expanded(child: Text(title)),
          const SizedBox(width: 12),
          end,
        ],
      );
}

/// Like [SwitchListTile], but the switch sits beside the title only, so the
/// explanation under it gets the full width of a phone.
class _SwitchRow extends StatelessWidget {
  final Widget secondary;
  final String title;
  final Widget subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  const _SwitchRow({
    required this.secondary,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final change = onChanged;
    return MergeSemantics(
      child: ListTile(
        leading: secondary,
        title: _TitleLine(title, Switch(value: value, onChanged: change)),
        subtitle: subtitle,
        enabled: change != null,
        onTap: change == null ? null : () => change(!value),
      ),
    );
  }
}

/// The version and build number, so a tester can tell which build this is.
class _Version extends StatefulWidget {
  const _Version();

  @override
  State<_Version> createState() => _VersionState();
}

class _VersionState extends State<_Version> {
  final _info = PackageInfo.fromPlatform();

  @override
  Widget build(BuildContext context) => FutureBuilder<PackageInfo>(
        future: _info,
        builder: (context, snapshot) {
          final info = snapshot.data;
          if (info == null) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Text(
              'Version ${info.version} (${info.buildNumber})',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          );
        },
      );
}

/// Says what is missing before notes can be made, and opens the fix.
class _SetupBanner extends StatelessWidget {
  final String message;
  final VoidCallback onTap;
  const _SetupBanner({required this.message, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      color: scheme.tertiaryContainer,
      child: ListTile(
        leading: Icon(Icons.warning_amber_rounded,
            color: scheme.onTertiaryContainer),
        title: Text(message,
            style: TextStyle(color: scheme.onTertiaryContainer)),
        trailing:
            Icon(Icons.chevron_right, color: scheme.onTertiaryContainer),
        onTap: onTap,
      ),
    );
  }
}

/// A settings sub-page: a title and a list of cards.
class _SubPage extends StatelessWidget {
  final String title;
  final List<Widget> children;
  const _SubPage({required this.title, required this.children});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(title)),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: children,
        ),
      );
}

/// Which provider transcribes, with the offline models for "On this device".
class _ProviderPage extends StatelessWidget {
  const _ProviderPage();

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final models = context.watch<ModelStore>();
    final s = state.settings;
    return _SubPage(
      title: 'Provider',
      children: [
        Card(
          child: RadioGroup<ProviderId>(
            groupValue: s.active,
            onChanged: (v) async {
              if (v == null) return;
              await s.setActive(v);
              state.refresh();
            },
            child: Column(
              children: [
                for (final id in ProviderId.values.where((p) => p.canTranscribe))
                  RadioListTile<ProviderId>(
                    value: id,
                    title: Text(id.label,
                        style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text(id.blurb),
                    secondary: id.needsKey
                        ? _KeyStatus(saved: s.hasKey(id))
                        : _KeyStatus(
                            saved: s.isReady(id),
                            yes: 'Model ready',
                            no: 'No model'),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (s.active == ProviderId.onDevice) ...[
          Card(child: _OfflineModels(store: s, onChanged: state.refresh)),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: _SpeakerModelsRow(
                installed: models.isInstalled(speakerModelsId),
                downloading: models.downloading == speakerModelsId,
                busy: models.downloading != null,
                progress: models.progress,
                onDownload: () => _downloadModel(
                    context, s, models, speakerModelsId, state.refresh),
                onCancel: models.cancel,
                onDelete: () async {
                  await models.delete(speakerModelsId);
                  state.refresh();
                },
              ),
            ),
          ),
        ] else
          Card(
            child: ListTile(
              leading: const Icon(Icons.key_outlined),
              title: Text('${s.active.label} API key'),
              subtitle: Text(s.hasKey(s.active) ? 'Saved' : 'Not added yet'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _open(context, const _ApiKeysPage()),
            ),
          ),
      ],
    );
  }
}

/// Who writes titles, summaries and clinical notes.
class _WrittenByPage extends StatelessWidget {
  const _WrittenByPage();

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final s = state.settings;
    String status(ProviderId id) =>
        s.hasKey(id) ? 'Key saved' : 'Needs a key · add it in API keys';
    return _SubPage(
      title: 'Written by',
      children: [
        Card(
          child: RadioGroup<ProviderId?>(
            // The transcription provider is offered only as "Same as
            // transcription", so picking it by name counts as that.
            groupValue: s.enrichment == s.active ? null : s.enrichment,
            onChanged: (v) async {
              await s.setEnrichment(v);
              state.refresh();
            },
            child: Column(
              children: [
                RadioListTile<ProviderId?>(
                  value: null,
                  enabled: s.active.canText,
                  title: const Text('Same as transcription'),
                  subtitle: Text(s.active.canText
                      ? '${s.active.label} · ${status(s.active)}'
                      : '${s.active.label} has no text model. Choose another '
                          'provider; it is used when you are online.'),
                ),
                for (final id in ProviderId.values
                    .where((p) => p.canText && p != s.active))
                  RadioListTile<ProviderId?>(
                    value: id,
                    title: Text(id.label),
                    subtitle: Text(id == ProviderId.openrouter
                        ? 'Free models available · ${status(id)}'
                        : status(id)),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Card(
          child: ListTile(
            leading: const Icon(Icons.key_outlined),
            title: const Text('API keys'),
            subtitle: Text(keysStatus(s)),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _open(context, const _ApiKeysPage()),
          ),
        ),
      ],
    );
  }
}

/// Read aloud to record a voice sample: a mix of sounds, about 20 seconds.
const _samplePassage =
    'The quick brown fox jumps over the lazy dog. I record my notes on this '
    'phone, and later I read them back. On Monday we met at half past nine '
    'to plan the week, check the numbers and agree on what comes next.';

/// How long the voice sample records for.
const _sampleLength = Duration(seconds: 20);

/// Why the input [levels] heard during a voice sample don't sound like
/// someone reading aloud, or null when they do. Reading has pauses between
/// words and sentences; silence is quiet throughout, and steady noise
/// (a fan, traffic, a broken microphone) never is.
String? sampleVerdict(List<double> levels) {
  if (levels.isEmpty) return 'Nothing was recorded. Try again.';
  final quiet = levels.where((v) => v < quietLevel).length / levels.length;
  if (quiet > 0.85) {
    return 'That was too quiet. Hold the phone closer and read aloud.';
  }
  if (quiet < 0.05) {
    return 'There was too much background noise to hear you clearly. Try '
        'again somewhere quieter.';
  }
  return null;
}

/// Records a short sample of the owner's voice, so their lines in
/// transcripts can be labelled "You".
class _VoicePage extends StatefulWidget {
  const _VoicePage();

  @override
  State<_VoicePage> createState() => _VoicePageState();
}

class _VoicePageState extends State<_VoicePage> {
  final _recorder = RecorderService();
  final _clock = Stopwatch();
  Timer? _ticker;
  bool _recording = false;
  bool _working = false;
  String? _message;
  StreamSubscription<double>? _levelSub;

  /// Input levels heard during the sample, to tell reading from noise.
  final _levels = <double>[];

  @override
  void dispose() {
    _ticker?.cancel();
    _levelSub?.cancel();
    _recorder.dispose();
    super.dispose();
  }

  Future<void> _record(AppState state) async {
    final models = state.settings.models.installedSpeakers();
    if (models == null) return;
    try {
      await _recorder.start(RecordingFormat.wav16kMono);
    } on MicPermissionDenied {
      setState(() => _message =
          'Microphone access is off. Enable it for Voice Notes in system settings.');
      return;
    }
    _clock
      ..reset()
      ..start();
    _levels.clear();
    _levelSub = _recorder.levels().listen(_levels.add);
    setState(() {
      _recording = true;
      _message = null;
    });
    _ticker = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (_clock.elapsed >= _sampleLength) {
        _finish(state, models.embedding);
      } else {
        setState(() {});
      }
    });
  }

  Future<void> _finish(AppState state, String embedding) async {
    _ticker?.cancel();
    await _levelSub?.cancel();
    _clock.stop();
    final sample = await _recorder.stop();
    setState(() {
      _recording = false;
      _working = true;
    });
    String message;
    try {
      final verdict = sampleVerdict(_levels);
      final print = sample == null || verdict != null
          ? null
          : await voiceprintOf(sample.path, embedding);
      if (verdict != null) {
        message = verdict;
      } else if (print == null) {
        message = 'That was too quiet to use. Try again somewhere quieter.';
      } else {
        await state.settings.setVoiceprint(print);
        state.refresh();
        message = 'Saved. New recordings label your lines "You".';
      }
    } catch (e) {
      message = 'Could not read the sample: $e';
    } finally {
      if (sample != null) {
        try {
          await File(sample.path).delete();
        } catch (_) {}
      }
    }
    if (mounted) {
      setState(() {
        _working = false;
        _message = message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final models = context.watch<ModelStore>();
    final s = state.settings;
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.5);
    final ready = models.isInstalled(speakerModelsId);
    return _SubPage(
      title: 'Your voice',
      children: [
        Text(
          'Read a short passage aloud once. Voice Notes then recognises you '
          'in recordings and labels your lines "You", which speaking feedback '
          'uses. Your voiceprint stays on this phone.',
          style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
        ),
        const SizedBox(height: 8),
        Text(
          'It works when "Identify speakers" is on, with Gemini or On this '
          'device. Short replies and people talking over each other may not '
          'be recognised; rename a speaker on the note if it gets one wrong.',
          style: muted,
        ),
        const SizedBox(height: 16),
        if (!ready)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: _SpeakerModelsRow(
                installed: false,
                downloading: models.downloading == speakerModelsId,
                busy: models.downloading != null,
                progress: models.progress,
                onDownload: () => _downloadModel(
                    context, s, models, speakerModelsId, state.refresh),
                onCancel: models.cancel,
                onDelete: () {},
              ),
            ),
          )
        else
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                      _recording
                          ? 'Keep reading… ${(_sampleLength - _clock.elapsed).inSeconds + 1} s'
                          : 'Read this aloud at your normal pace',
                      style: theme.textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Text(_samplePassage,
                      style: theme.textTheme.bodyLarge?.copyWith(height: 1.5)),
                  if (_recording) ...[
                    const SizedBox(height: 12),
                    LinearProgressIndicator(
                        value: _clock.elapsedMilliseconds /
                            _sampleLength.inMilliseconds),
                  ],
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _recording || _working
                        ? null
                        : () => _record(state),
                    icon: _working
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.mic),
                    label: Text(_working
                        ? 'Saving…'
                        : s.voiceprint == null
                            ? 'Record sample'
                            : 'Record again'),
                  ),
                ],
              ),
            ),
          ),
        if (_message != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 12, 4, 0),
            child: Text(_message!, style: theme.textTheme.bodyMedium),
          ),
        if (s.voiceprint != null) ...[
          const SizedBox(height: 12),
          Card(
            child: ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete my voiceprint'),
              subtitle: const Text('New recordings stop labelling you.'),
              onTap: () async {
                await s.setVoiceprint(null);
                state.refresh();
                if (mounted) setState(() => _message = 'Voiceprint deleted.');
              },
            ),
          ),
        ],
      ],
    );
  }
}

/// Every provider's API key in one place, with its model names.
class _ApiKeysPage extends StatelessWidget {
  const _ApiKeysPage();

  Future<void> _openGuide(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await launchUrl(Uri.parse(apiKeyGuideUrl),
        mode: LaunchMode.externalApplication);
    if (!ok) {
      messenger.showSnackBar(
          const SnackBar(content: Text('Could not open the guide: $apiKeyGuideUrl')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final s = state.settings;
    final ids = ProviderId.values.where((p) => p.needsKey).toList();
    return _SubPage(
      title: 'API keys',
      children: [
        Card(
          child: Column(
            children: [
              for (final id in ids) ...[
                if (id != ids.first) const Divider(),
                _KeyTile(
                  key: ValueKey('key_${id.name}'),
                  id: id,
                  store: s,
                  onSaved: state.refresh,
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        Card(
          child: ListTile(
            leading: const Icon(Icons.help_outline),
            title: const Text('How to get an API key'),
            subtitle: const Text(
                'Step-by-step guides for Sarvam, OpenAI and Gemini. '
                'As of October 2026, Gemini has a free tier.'),
            trailing: const Icon(Icons.open_in_new, size: 18),
            onTap: () => _openGuide(context),
          ),
        ),
      ],
    );
  }
}

/// One provider's key and model names. Changes save as you type.
class _KeyTile extends StatefulWidget {
  final ProviderId id;
  final SettingsStore store;
  final VoidCallback onSaved;
  const _KeyTile({
    super.key,
    required this.id,
    required this.store,
    required this.onSaved,
  });

  @override
  State<_KeyTile> createState() => _KeyTileState();
}

class _KeyTileState extends State<_KeyTile> {
  late final _key = TextEditingController(text: widget.store.apiKey(widget.id));
  late final _stt = TextEditingController(text: widget.store.sttModel(widget.id));
  late final _text = TextEditingController(text: widget.store.textModel(widget.id));
  bool _hide = true;
  Timer? _pending;

  /// Open at first when the provider is in use but has no key.
  late bool _expanded = !widget.store.hasKey(widget.id) &&
      (widget.store.active == widget.id ||
          widget.store.textActive == widget.id);

  @override
  void dispose() {
    if (_pending?.isActive ?? false) {
      _pending!.cancel();
      _save();
    }
    _key.dispose();
    _stt.dispose();
    _text.dispose();
    super.dispose();
  }

  void _changed(String _) {
    _pending?.cancel();
    _pending = Timer(const Duration(milliseconds: 400), _save);
  }

  Future<void> _save() async {
    final id = widget.id;
    final key = _key.text, stt = _stt.text, text = _text.text;
    await widget.store.setApiKey(id, key);
    await widget.store.setModels(id,
        stt: id.canTranscribe ? stt : null, text: id.canText ? text : null);
    widget.onSaved();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.store;
    final id = widget.id;
    final d = modelDefaults[id]!;
    final uses = [
      if (s.active == id) 'transcribes',
      if (s.textActive == id) 'writes titles',
    ];
    return ExpansionTile(
      shape: const Border(),
      initiallyExpanded: _expanded,
      onExpansionChanged: (v) => setState(() => _expanded = v),
      title: Text(id.label, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text(uses.isEmpty
          ? id.blurb
          : 'In use: ${uses.join(' and ')}'),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _KeyStatus(saved: s.hasKey(id)),
          const SizedBox(width: 8),
          Icon(_expanded ? Icons.expand_less : Icons.expand_more),
        ],
      ),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      children: [
        TextField(
          controller: _key,
          obscureText: _hide,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: _changed,
          decoration: InputDecoration(
            border: const OutlineInputBorder(),
            labelText: '${id.label} API key',
            helperText: 'Saved as you type',
            suffixIcon: IconButton(
              icon: Icon(_hide ? Icons.visibility : Icons.visibility_off),
              onPressed: () => setState(() => _hide = !_hide),
            ),
          ),
        ),
        ExpansionTile(
          shape: const Border(),
          tilePadding: EdgeInsets.zero,
          title: Text('Advanced: model names',
              style: Theme.of(context).textTheme.bodyMedium),
          childrenPadding: const EdgeInsets.only(bottom: 8),
          children: [
            if (id.canTranscribe)
              TextField(
                controller: _stt,
                autocorrect: false,
                onChanged: _changed,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  labelText: 'Transcription model',
                  helperText: 'Default: ${d.stt}',
                ),
              ),
            if (id.canTranscribe && id.canText) const SizedBox(height: 12),
            if (id.canText)
              TextField(
                controller: _text,
                autocorrect: false,
                onChanged: _changed,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  labelText: 'Text model (summary, clinical note)',
                  helperText: 'Default: ${d.text}',
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// "Key saved" or "No key" beside a provider.
class _KeyStatus extends StatelessWidget {
  final bool saved;
  final String yes;
  final String no;
  const _KeyStatus(
      {required this.saved, this.yes = 'Key saved', this.no = 'No key'});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text(
      saved ? yes : no,
      style: theme.textTheme.labelMedium?.copyWith(
        fontWeight: FontWeight.w600,
        color: saved
            ? theme.colorScheme.primary
            : theme.colorScheme.onSurfaceVariant,
      ),
    );
  }
}

class _Header extends StatelessWidget {
  final String text;
  const _Header(this.text);

  @override
  Widget build(BuildContext context) =>
      SectionLabel(text, padding: const EdgeInsets.fromLTRB(4, 24, 4, 8));
}
String _size(int bytes) {
  final mb = bytes / (1024 * 1024);
  return mb >= 1000 ? '${(mb / 1024).toStringAsFixed(1)} GB' : '${mb.round()} MB';
}

/// Downloads [id], reporting a failure in a snack bar.
Future<void> _downloadModel(BuildContext context, SettingsStore store,
    ModelStore models, String id, VoidCallback onChanged) async {
  final messenger = ScaffoldMessenger.of(context);
  final err = await models.download(id);
  if (err != null) {
    messenger.showSnackBar(SnackBar(content: Text(err)));
    return;
  }
  if (!models.isInstalled(id)) return; // Cancelled.
  // The first model downloaded is the one used.
  if (store.offlineModel == id) await store.setOfflineModel(id);
  onChanged();
}

/// Downloads, picks and deletes the models used offline.
class _OfflineModels extends StatefulWidget {
  final SettingsStore store;
  final VoidCallback onChanged;
  const _OfflineModels({required this.store, required this.onChanged});

  @override
  State<_OfflineModels> createState() => _OfflineModelsState();
}

class _OfflineModelsState extends State<_OfflineModels> {
  /// The model shown below the menu; the one in use until another is picked.
  String? _viewing;

  SettingsStore get store => widget.store;

  Future<void> _delete(
      BuildContext context, ModelStore models, OfflineModel m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('Delete the ${m.label} model?'),
        content: Text(
            'This frees ${_size(m.size)}. You can download it again later.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true) return;
    await models.delete(m.id);
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final models = context.watch<ModelStore>();
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.4);
    final selected = store.offlineModel;
    final catalog = models.catalog;
    final shown = catalog.firstWhere(
        (m) => m.id == (_viewing ?? models.downloading ?? selected),
        orElse: () => catalog.first);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Offline model', style: theme.textTheme.titleSmall),
          const SizedBox(height: 4),
          Text(
            'Download once, then transcribe without internet. Wi-Fi '
            'recommended. Sarvam is still the best for Indian languages.',
            style: muted,
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            // Keyed so the menu follows [shown] when it changes.
            key: ValueKey(shown.id),
            initialValue: shown.id,
            isExpanded: true,
            decoration: const InputDecoration(
                labelText: 'Model', border: OutlineInputBorder()),
            items: [
              for (final m in catalog)
                DropdownMenuItem(
                  value: m.id,
                  child: Text(
                    '${m.label}${m.id == selected ? ' (in use)' : models.isInstalled(m.id) ? ' (downloaded)' : ''}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (v) => setState(() => _viewing = v),
          ),
          const SizedBox(height: 12),
          _ModelDetail(
            model: shown,
            installed: models.isInstalled(shown.id),
            selected: selected == shown.id,
            downloading: models.downloading == shown.id,
            busy: models.downloading != null,
            progress: models.progress,
            onSelect: () async {
              await store.setOfflineModel(shown.id);
              widget.onChanged();
            },
            onDownload: () => _downloadModel(
                context, store, models, shown.id, widget.onChanged),
            onCancel: models.cancel,
            onDelete: () => _delete(context, models, shown),
          ),
          if (store.translate &&
              models.byId(selected)?.canTranslate == false)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'The selected model cannot translate to English, so notes '
                'transcribed with it have only the original language.',
                style: muted,
              ),
            ),
        ],
      ),
    );
  }
}

/// One model: what it is, and the buttons to get, use or remove it.
class _ModelDetail extends StatelessWidget {
  final OfflineModel model;
  final bool installed;
  final bool selected;
  final bool downloading;

  /// Some download is running; only one runs at a time.
  final bool busy;
  final double progress;
  final VoidCallback onSelect;
  final VoidCallback onDownload;
  final VoidCallback onCancel;
  final VoidCallback onDelete;
  const _ModelDetail({
    required this.model,
    required this.installed,
    required this.selected,
    required this.downloading,
    required this.busy,
    required this.progress,
    required this.onSelect,
    required this.onDownload,
    required this.onCancel,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(model.blurb, style: theme.textTheme.bodyMedium),
        const SizedBox(height: 4),
        Text(_size(model.size),
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        const SizedBox(height: 8),
        if (downloading)
          Row(
            children: [
              Expanded(child: LinearProgressIndicator(value: progress)),
              const SizedBox(width: 12),
              Text('${(progress * 100).floor()}%',
                  style: const TextStyle(
                      fontFeatures: [FontFeature.tabularFigures()])),
              TextButton(onPressed: onCancel, child: const Text('Cancel')),
            ],
          )
        else
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (!installed)
                FilledButton.tonal(
                  onPressed: busy ? null : onDownload,
                  child: const Text('Download'),
                )
              else ...[
                if (selected)
                  const Chip(
                      avatar: Icon(Icons.check, size: 18),
                      label: Text('In use'))
                else
                  FilledButton(
                      onPressed: onSelect, child: const Text('Use this model')),
                TextButton.icon(
                  onPressed: onDelete,
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Delete'),
                ),
              ],
            ],
          ),
      ],
    );
  }
}

/// Download, cancel or delete the small models that tell voices apart.
class _SpeakerModelsRow extends StatelessWidget {
  final bool installed;
  final bool downloading;
  final bool busy;
  final double progress;
  final VoidCallback onDownload;
  final VoidCallback onCancel;
  final VoidCallback onDelete;
  const _SpeakerModelsRow({
    required this.installed,
    required this.downloading,
    required this.busy,
    required this.progress,
    required this.onDownload,
    required this.onCancel,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final Widget action = downloading
        ? TextButton(onPressed: onCancel, child: const Text('Cancel'))
        : installed
            ? IconButton(
                tooltip: 'Delete speaker models',
                icon: const Icon(Icons.delete_outline),
                onPressed: onDelete,
              )
            : OutlinedButton(
                onPressed: busy ? null : onDownload,
                child: const Text('Download'),
              );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.record_voice_over_outlined,
                color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Speaker models · ${_size(speakerSegmentationFile.size + speakerEmbeddingFile.size)}',
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  Text('Tell voices apart. Needed for "Identify speakers".',
                      style: theme.textTheme.bodySmall),
                ],
              ),
            ),
            action,
          ],
        ),
        if (downloading)
          Padding(
            padding: const EdgeInsets.fromLTRB(36, 8, 8, 0),
            child: LinearProgressIndicator(value: progress),
          ),
      ],
    );
  }
}
