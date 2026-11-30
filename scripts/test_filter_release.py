#!/usr/bin/env python3
"""Local filter release fixtures. Run with python3 -I scripts/test_filter_release.py."""

from copy import deepcopy
import hashlib
import importlib.util
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import patch


# -I removes the script directory from sys.path. Load the sibling explicitly.
SCRIPT = Path(__file__).resolve().with_name('check_filter_release.py')
SPEC = importlib.util.spec_from_file_location('check_filter_release', SCRIPT)
check = importlib.util.module_from_spec(SPEC)
with patch.object(sys, 'dont_write_bytecode', True):
    SPEC.loader.exec_module(check)
ROOT = SCRIPT.parent.parent


def release(version, *, draft=False, prerelease=False, developer=True):
    binaries = ('Flowlight.dmg', 'SHA256SUMS.txt', 'RELEASE-MANIFEST.json') if (
        tuple(map(int, version.split('.'))) >= (0, 19, 4)
    ) else ('Flowlight.dmg', f'Flowlight-{version}.pkg')
    return {
        'tag_name': f'v{version}',
        'draft': draft,
        'prerelease': prerelease,
        'published_at': '2026-11-27T08:00:00Z',
        'assets': ([{'name': name, 'state': 'uploaded', 'size': 123} for name in
                    binaries] if developer else []),
    }


class MetadataTests(unittest.TestCase):
    def test_highest_eligible_numeric_version_across_all_pages(self):
        data = [[release('0.19.4', draft=True), release('0.19.3', developer=False),
                 release('0.19.2', prerelease=True), release('0.18.9')],
                [release('0.18.12'), release('0.18.14'), release('0.18.13'), release('0.19.5')]]
        self.assertEqual(check.release_baseline(data, '0.19.5'), 'v0.18.14')
        self.assertEqual(check.release_baseline(data, '0.19.5', pr=True), 'v0.19.5')

    def test_dmg_only_release_becomes_the_baseline_after_publication(self):
        data = [[release('0.19.3'), release('0.19.4')]]
        self.assertEqual(check.release_baseline(data, '0.19.4'), 'v0.19.3')
        self.assertEqual(check.release_baseline(data, '0.19.4', pr=True), 'v0.19.4')
        self.assertEqual(check.release_baseline(data, '0.19.5'), 'v0.19.4')

    def test_bad_dmg_only_asset_set_does_not_silently_use_an_older_baseline(self):
        old, modern = release('0.19.3'), release('0.19.4')
        dmg, sums, manifest = modern['assets']
        pkg = {**dmg, 'name': 'Flowlight-0.19.4.pkg'}
        for wrong_assets in ([], [dmg, sums], [sums, manifest], [dmg, pkg, sums, manifest]):
            with self.subTest(assets=wrong_assets), self.assertRaisesRegex(check.CheckError, 'unexpected DMG-only'):
                check.release_baseline([[old, {**modern, 'assets': wrong_assets}]], '0.19.5')

    def test_bad_metadata_fails_closed(self):
        good = release('0.18.12')
        corrupted = deepcopy(good)
        corrupted['assets'][1]['state'] = 'starter'
        for data, error in (
            ([good], 'array of pages'),
            ([[good, good]], 'duplicate release tag'),
            ([[{**good, 'draft': 'false'}]], 'draft/prerelease'),
            ([[{**good, 'published_at': None}]], 'published_at'),
            ([[{**good, 'tag_name': 'v0.18.012'}]], 'invalid short version'),
            ([[corrupted]], 'uploaded, nonempty'),
            ([[release('0.18.11')]], 'no eligible'),
            ([[release('0.18.13'), {**good, 'assets': good['assets'][:1]}]], 'no eligible'),
        ):
            with self.subTest(data=data), self.assertRaisesRegex(check.CheckError, error):
                check.release_baseline(data, '0.18.13')


class Overlay(check.Snapshot):
    """Overlay a committed snapshot in memory; never touch Git refs or the worktree."""

    def __init__(self, original):
        self.root = original.root
        self.commit = original.commit
        self.files = original.files.copy()
        self.overrides = {}

    def put(self, name, data):
        self.overrides[name] = data
        self.files[name] = ('100644', 'blob', hashlib.sha256(data).hexdigest())

    def read(self, path):
        return self.overrides[path] if path in self.overrides else super().read(path)


class ProjectTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.boot = check.resolve_tag(ROOT, check.BOOTSTRAP_TAG)
        cls.snapshot = check.Snapshot(ROOT, cls.boot)
        cls.old = check.Project(cls.snapshot)
        cls.old_pair, path, info = cls.old.filter_identity(legacy=True)
        cls.old_projection = cls.old.projection(path, info)
        cls.project_data = {
            'archiveVersion': '1', 'objectVersion': '77', 'classes': {}, 'objects': cls.old.objects,
            'rootObject': next(key for key, value in cls.old.objects.items() if value is cls.old.project),
        }

    def candidate(self, *, app=('0.18.13', '97'), filter_pair=check.BOOTSTRAP_PAIR, new_file=None, edit_graph=None):
        overlay = Overlay(self.snapshot)
        data = deepcopy(self.project_data)
        objects = data['objects']

        def settings(obj):
            configs = objects[obj['buildConfigurationList']]['buildConfigurations']
            return next(objects[config]['buildSettings'] for config in configs if objects[config]['name'] == 'Release')

        settings(objects[data['rootObject']]).update(zip(check.APP_KEYS, app))
        target = objects[self.old.targets['FlowlightExtension']]
        settings(target).update(zip(check.FILTER_KEYS, filter_pair))
        if edit_graph:
            edit_graph(data, target, settings)
        overlay.put(check.PROJECT_FILE, plistlib.dumps(data))
        path = 'FlowlightExtension/Info.plist'
        info = plistlib.loads(self.snapshot.read(path))
        info.update(zip(check.PLIST_KEYS, check.plist_refs(check.FILTER_KEYS)))
        overlay.put(path, plistlib.dumps(info))
        if new_file:
            overlay.put(*new_file)
        return check.Project(overlay)

    def outcome(self, candidate):
        pair, path, info = candidate.filter_identity()
        return check.verify_transition(self.old_pair, pair, self.old_projection, candidate.projection(path, info))

    def test_legacy_bootstrap_normalizes_to_independent_versions(self):
        self.assertEqual(self.boot, check.BOOTSTRAP_COMMIT)
        self.assertEqual(self.old_pair, check.BOOTSTRAP_PAIR)
        self.assertIn('unchanged', self.outcome(self.candidate(app=check.BOOTSTRAP_PAIR)))
        self.assertIn('unchanged', self.outcome(self.candidate()))
        self.assertEqual(check.validate_historical(ROOT, self.boot, self.old, self.boot),
                         (check.BOOTSTRAP_TAG, check.BOOTSTRAP_PAIR))
        old_tag = 'v0.18.11'
        commit = check.resolve_tag(ROOT, old_tag)
        historical = check.Project(check.Snapshot(ROOT, commit))
        self.assertEqual(check.validate_historical(ROOT, commit, historical, self.boot), (old_tag, ('0.18.11', '95')))
        self.assertIn('historical Developer filter 0.18.12/96',
                      check.compare(ROOT, self.boot, self.old, [[]], allow_historical=True))
        with self.assertRaisesRegex(check.CheckError, 'exactly at'):
            check.compare(ROOT, 'different-head', self.old, [[]], allow_historical=True)
        with patch.object(check, 'resolve_commit', return_value='wrong-commit'):
            with self.assertRaisesRegex(check.CheckError, 'must resolve to'):
                check.resolve_tag(ROOT, check.BOOTSTRAP_TAG)

    def test_previous_stable_comparison_and_pr_same_version(self):
        metadata = [[release(check.BOOTSTRAP_PAIR[0])]]
        self.assertIn('unchanged', check.compare(ROOT, self.boot, self.candidate(), metadata))
        self.assertIn('unchanged', check.compare(ROOT, self.boot, self.candidate(app=check.BOOTSTRAP_PAIR), metadata, pr=True))
        with self.assertRaisesRegex(check.CheckError, 'no eligible'):
            check.compare(ROOT, self.boot, self.candidate(app=check.BOOTSTRAP_PAIR), metadata)
        with self.assertRaisesRegex(check.CheckError, 'rev-parse'):
            check.compare(ROOT, self.boot, self.candidate(app=('999.0.1', '100')),
                          [[release('999.0.0'), release(check.BOOTSTRAP_PAIR[0])]])

    def test_dmg_only_filter_must_also_exceed_last_testflight_build(self):
        metadata = [[release(check.BOOTSTRAP_PAIR[0])]]
        change = ('Shared/IPCProtocol.swift', self.snapshot.read('Shared/IPCProtocol.swift') + b'\n')
        stale = self.candidate(app=('0.19.4', '106'), filter_pair=('0.19.4', '105'), new_file=change)
        with self.assertRaisesRegex(check.CheckError, 'must exceed the last TestFlight filter build 105'):
            check.compare(ROOT, self.boot, stale, metadata)
        current = self.candidate(app=('0.19.4', '106'), filter_pair=('0.19.4', '106'), new_file=change)
        self.assertIn('changed Developer filter inputs', check.compare(ROOT, self.boot, current, metadata))

    def test_published_dmg_only_pair_is_reused_by_same_version_pr_and_unchanged_next_version(self):
        change = ('Shared/IPCProtocol.swift', self.snapshot.read('Shared/IPCProtocol.swift') + b'\n')
        published = self.candidate(app=('0.19.4', '106'), filter_pair=('0.19.4', '106'), new_file=change)
        next_release = self.candidate(app=('0.19.5', '107'), filter_pair=('0.19.4', '106'), new_file=change)
        metadata = [[release('0.19.3'), release('0.19.4')]]
        # Exercising baseline selection without creating a synthetic release ref in this checkout.
        with patch.object(check, 'resolve_tag', return_value=self.boot), patch.object(check, 'Project', return_value=published):
            self.assertIn('v0.19.4 0.19.4/106 -> v0.19.4 0.19.4/106: unchanged',
                          check.compare(ROOT, self.boot, published, metadata, pr=True))
            self.assertIn('v0.19.4 0.19.4/106 -> v0.19.5 0.19.4/106: unchanged',
                          check.compare(ROOT, self.boot, next_release, metadata))

    def test_non_compiled_changes_preserve_pair(self):
        for filename in ('Flowlight/App/TrafficMonitor.swift', 'FlowlightExtension/UncompiledNotes.txt'):
            with self.subTest(filename=filename):
                self.assertIn('unchanged', self.outcome(self.candidate(new_file=(filename, b'changed'))))
        with self.assertRaisesRegex(check.CheckError, 'unchanged Developer filter inputs'):
            self.outcome(self.candidate(filter_pair=('0.18.13', '97')))

    def test_shared_and_extension_input_changes_require_a_build_bump(self):
        for filename in ('Shared/IPCProtocol.swift', 'FlowlightExtension/FilterDataProvider.swift',
                         'FlowlightExtension/FlowlightExtension.entitlements'):
            data = self.snapshot.read(filename) + b'\n'
            with self.subTest(filename=filename):
                with self.assertRaisesRegex(check.CheckError, 'changed Developer filter inputs'):
                    self.outcome(self.candidate(new_file=(filename, data)))
                self.assertIn('changed Developer filter inputs',
                              self.outcome(self.candidate(new_file=(filename, data), filter_pair=('0.18.12', '97'))))
                with self.assertRaisesRegex(check.CheckError, 'higher build and a nondecreasing short version'):
                    self.outcome(self.candidate(new_file=(filename, data), filter_pair=('0.18.11', '98')))
                with self.assertRaisesRegex(check.CheckError, 'higher build and a nondecreasing short version'):
                    self.outcome(self.candidate(new_file=(filename, data), filter_pair=('0.18.13', '95')))

    def test_membership_linkage_and_inherited_release_settings(self):
        def remove_first_source(data, target, _):
            data['objects'][target['buildPhases'][0]]['files'].pop(0)

        def remove_first_framework(data, target, _):
            data['objects'][target['buildPhases'][1]]['files'].pop(0)

        def new_deployment_target(data, _, settings):
            settings(data['objects'][data['rootObject']])['MACOSX_DEPLOYMENT_TARGET'] = '16.0'

        for edit in (remove_first_source, remove_first_framework, new_deployment_target):
            with self.subTest(edit=edit.__name__):
                with self.assertRaisesRegex(check.CheckError, 'changed Developer filter inputs'):
                    self.outcome(self.candidate(edit_graph=edit))
                self.assertIn('changed Developer filter inputs',
                              self.outcome(self.candidate(edit_graph=edit, filter_pair=('0.18.13', '97'))))

    def test_resource_contents_and_path_are_part_of_the_projection(self):
        filename = 'FlowlightExtension/ReferenceData.json'

        def add_resource(data, target, _):
            data['objects'].update({
                'test-resource-file': {'isa': 'PBXFileReference', 'path': filename, 'sourceTree': 'SOURCE_ROOT'},
                'test-resource-build-file': {'isa': 'PBXBuildFile', 'fileRef': 'test-resource-file'},
                'test-resource-phase': {'isa': 'PBXResourcesBuildPhase', 'files': ['test-resource-build-file']},
            })
            target['buildPhases'].append('test-resource-phase')

        def resources(contents):
            candidate = self.candidate(filter_pair=('0.18.13', '97'), edit_graph=add_resource,
                                       new_file=(filename, contents))
            pair, path, info = candidate.filter_identity()
            return pair, candidate.projection(path, info)

        pair, first = resources(b'{"enabled":true}')
        self.assertIn('changed Developer filter inputs', check.verify_transition(self.old_pair, pair, self.old_projection, first))
        same_pair, second = resources(b'{"enabled":false}')
        with self.assertRaisesRegex(check.CheckError, 'changed Developer filter inputs'):
            check.verify_transition(pair, same_pair, first, second)

    def test_ids_are_not_part_of_the_projection(self):
        def regenerate_ids(data, *_):
            ids = {key: f'regenerated-{key}' for key in data['objects']}

            def replace(value):
                if isinstance(value, dict):
                    return {ids.get(key, key): replace(child) for key, child in value.items()}
                if isinstance(value, list):
                    return [replace(child) for child in value]
                return ids.get(value, value) if isinstance(value, str) else value

            translated = replace(data)
            data.clear()
            data.update(translated)

        self.assertIn('unchanged', self.outcome(self.candidate(edit_graph=regenerate_ids)))

    def test_unsupported_build_inputs_and_version_wiring_fail_closed(self):
        def change_phase_type(data, target, _):
            data['objects'][target['buildPhases'][0]]['isa'] = 'PBXShellScriptBuildPhase'

        def add_base_configuration(data, target, _):
            objects = data['objects']
            for config in objects[target['buildConfigurationList']]['buildConfigurations']:
                if objects[config]['name'] == 'Release':
                    objects[config]['baseConfigurationReference'] = 'unexpected'

        def introduce_file_setting(_, target, settings):
            settings(target)['SWIFT_OBJC_BRIDGING_HEADER'] = 'Headers/Bridging.h'

        for edit, message in ((change_phase_type, 'unsupported Xcode object type'),
                              (add_base_configuration, 'xcconfig is unsupported'),
                              (introduce_file_setting, 'unsupported Release build setting')):
            with self.subTest(edit=edit.__name__), self.assertRaisesRegex(check.CheckError, message):
                self.outcome(self.candidate(edit_graph=edit))
        with self.assertRaisesRegex(check.CheckError, 'invalid short version'):
            self.old.filter_identity()


class ProductTests(unittest.TestCase):
    app = ('0.18.13', '97')
    filter_pair = check.BOOTSTRAP_PAIR

    def test_both_effective_release_targets(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            settings_by_target = {}
            for target, config, bundle_id in check.TARGETS:
                keys, pair = ((check.FILTER_KEYS, self.filter_pair) if target == 'FlowlightExtension'
                              else (check.APP_KEYS, self.app))
                path = root / f'{target}.plist'
                path.write_bytes(plistlib.dumps(dict(zip(check.PLIST_KEYS, check.plist_refs(keys)))))
                settings_by_target[(target, config)] = {
                    'CONFIGURATION': config, 'PRODUCT_BUNDLE_IDENTIFIER': bundle_id, 'INFOPLIST_FILE': path.name,
                    **dict(zip(keys, pair)),
                }
            with patch.object(check, 'target_settings', side_effect=lambda _, target, config: settings_by_target[(target, config)]):
                self.assertIn('Effective Developer settings', check.check_settings(root, self.app, self.filter_pair, check.FILTER_KEYS))
                settings_by_target[('FlowlightExtension', 'Release')]['FL_FILTER_BUILD'] = '97'
                with self.assertRaisesRegex(check.CheckError, 'FlowlightExtension .* effective version/build'):
                    check.check_settings(root, self.app, self.filter_pair, check.FILTER_KEYS)

    def test_bundle_pins_embedded_filter_independently(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / 'Flowlight.app'
            contents = app / 'Contents'
            extension = contents / 'Library' / 'SystemExtensions' / f'{check.FILTER_ID}.systemextension' / 'Contents'
            extension.mkdir(parents=True)

            def info(path, bundle_id, pair):
                return path.write_bytes(plistlib.dumps({'CFBundleIdentifier': bundle_id, **dict(zip(check.PLIST_KEYS, pair))}))

            info(contents / 'Info.plist', check.APP_ID, self.app)
            info(extension / 'Info.plist', check.FILTER_ID, self.filter_pair)
            self.assertIn('filter 0.18.12/96', check.check_bundle(app, self.app, self.filter_pair))
            info(extension / 'Info.plist', check.FILTER_ID, self.app)
            with self.assertRaisesRegex(check.CheckError, 'embedded Developer filter is 0.18.13/97'):
                check.check_bundle(app, self.app, self.filter_pair)
            info(contents / 'Info.plist', check.APP_ID, self.filter_pair)
            with self.assertRaisesRegex(check.CheckError, 'Developer app is 0.18.12/96'):
                check.check_bundle(app, self.app, self.filter_pair)


if __name__ == '__main__':
    unittest.main()
