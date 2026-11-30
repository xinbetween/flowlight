#!/usr/bin/env python3
"""Verify Developer filter version continuity and the app and filter release identities."""

import argparse
from collections import defaultdict
from datetime import datetime
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET


PROJECT = 'Flowlight.xcodeproj'
PROJECT_FILE = f'{PROJECT}/project.pbxproj'
SCHEME_FILE = f'{PROJECT}/xcshareddata/xcschemes/Flowlight.xcscheme'
BOOTSTRAP_TAG = 'v0.18.12'
BOOTSTRAP_COMMIT = '64c2d0a646369b41b7866f1891b4516f11fa79a6'
BOOTSTRAP_PAIR = ('0.18.12', '96')
DMG_ONLY_SINCE = (0, 19, 4)
LAST_TESTFLIGHT_FILTER_BUILD = 105
APP_ID = 'com.flowlight.app'
FILTER_ID = f'{APP_ID}.filter'
APP_KEYS = ('MARKETING_VERSION', 'CURRENT_PROJECT_VERSION')
FILTER_KEYS = ('FL_FILTER_SHORT_VERSION', 'FL_FILTER_BUILD')
PLIST_KEYS = ('CFBundleShortVersionString', 'CFBundleVersion')
VERSION_KEYS = APP_KEYS + FILTER_KEYS
VERSION_REFERENCE = re.compile(r'\$[({](?:' + '|'.join(VERSION_KEYS) + r')(?=[:})])')
VERSION = re.compile(r'(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)')
BUILD = re.compile(r'[1-9][0-9]*')
TARGETS = (
    ('Flowlight', 'Release', APP_ID),
    ('FlowlightExtension', 'Release', FILTER_ID),
)


class CheckError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise CheckError(message)


def version_number(value):
    match = VERSION.fullmatch(value) if isinstance(value, str) else None
    require(match, f'invalid short version {value!r}; expected MAJOR.MINOR.PATCH')
    return tuple(map(int, match.groups()))


def version_pair(data, keys, label):
    short, build = (data.get(key) for key in keys)
    version_number(short)
    require(isinstance(build, str) and BUILD.fullmatch(build), f'{label}: invalid numeric build {build!r}')
    return short, build


def display(pair):
    return '/'.join(pair)


def release_baseline(pages, candidate, *, pr=False):
    """Select against all pages of `gh api --paginate --slurp .../releases`."""
    require(isinstance(pages, list) and pages and all(isinstance(p, list) for p in pages),
            'expected paginated, slurped GitHub release metadata (an array of pages)')
    candidate_version = version_number(candidate)
    minimum = version_number(BOOTSTRAP_PAIR[0])
    seen = set()
    eligible = []
    for page in pages:
        for row in page:
            require(isinstance(row, dict), 'invalid GitHub release object')
            tag = row.get('tag_name')
            require(isinstance(tag, str) and tag and tag not in seen, f'invalid or duplicate release tag {tag!r}')
            seen.add(tag)
            require(type(row.get('draft')) is bool and type(row.get('prerelease')) is bool,
                    f'{tag}: missing or invalid draft/prerelease status')
            if row['draft'] or row['prerelease']:
                continue
            published = row.get('published_at')
            require(isinstance(published, str), f'{tag}: missing published_at for stable release')
            try:
                timestamp = datetime.fromisoformat(published.replace('Z', '+00:00'))
                require(timestamp.tzinfo is not None, f'{tag}: missing publication time zone')
            except ValueError as exc:
                raise CheckError(f'{tag}: invalid published_at') from exc
            assets = row.get('assets')
            require(isinstance(assets, list), f'{tag}: missing or invalid release assets')
            names = {}
            for asset in assets:
                require(isinstance(asset, dict) and isinstance(asset.get('name'), str),
                        f'{tag}: invalid release asset')
                name = asset['name']
                require(name not in names, f'{tag}: duplicate release asset {name!r}')
                names[name] = asset
            # Historical releases could target a different distribution. Stable version tags from the
            # DMG-only era are Developer releases; malformed assets must not select a stale baseline.
            has_installers = 'Flowlight.dmg' in names or any(
                n.startswith('Flowlight-') and n.endswith('.pkg') for n in names)
            if not has_installers and not (tag.startswith('v') and VERSION.fullmatch(tag[1:])):
                continue
            require(tag.startswith('v'), f'{tag!r}: invalid Developer release tag')
            number = version_number(tag[1:])
            if number < minimum or number > candidate_version or (number == candidate_version and not pr):
                continue
            if number >= DMG_ONLY_SINCE:
                # These are the exact public assets produced by the verified release workflow.
                expected = ('Flowlight.dmg', 'SHA256SUMS.txt', 'RELEASE-MANIFEST.json')
                require(set(expected) == names.keys(), f'{tag}: unexpected DMG-only public asset set')
            else:
                expected = ('Flowlight.dmg', f'Flowlight-{tag[1:]}.pkg')
                if any(name not in names for name in expected):
                    continue
            for name in expected:
                asset = names[name]
                require(asset.get('state') == 'uploaded' and type(asset.get('size')) is int and asset['size'] > 0,
                        f'{tag}: {name} is not an uploaded, nonempty asset')
            eligible.append((number, tag))
    require(eligible, f'no eligible published Developer baseline for v{candidate}')
    return max(eligible)[1]


def run(command, *, cwd, data=None, env=None):
    result = subprocess.run(command, cwd=cwd, input=data, capture_output=True, env=env, check=False)
    if result.returncode:
        detail = result.stderr.decode(errors='replace').strip()
        raise CheckError(f'{" ".join(map(str, command))} failed ({result.returncode})' + (f': {detail}' if detail else ''))
    return result.stdout


def git(root, *args):
    return run(['git', '--no-replace-objects', *args], cwd=root, env={**os.environ, 'GIT_NO_LAZY_FETCH': '1'})


def resolve_commit(root, ref):
    return git(root, 'rev-parse', '--verify', '--end-of-options', f'{ref}^{{commit}}').decode().strip()


def resolve_tag(root, tag):
    require(tag.startswith('v'), f'invalid release tag {tag!r}')
    version_number(tag[1:])
    commit = resolve_commit(root, f'refs/tags/{tag}')
    if tag == BOOTSTRAP_TAG:
        require(commit == BOOTSTRAP_COMMIT, f'{BOOTSTRAP_TAG} must resolve to {BOOTSTRAP_COMMIT}, got {commit}')
    return commit


class Snapshot:
    def __init__(self, root, commit):
        self.root = root
        self.commit = commit
        self.files = {}
        for entry in git(root, 'ls-tree', '-rz', '--full-tree', commit).split(b'\0'):
            if entry:
                record, path = entry.split(b'\t', 1)
                mode, kind, object_id = record.decode().split()
                self.files[os.fsdecode(path)] = (mode, kind, object_id)

    def file(self, path):
        entry = self.files.get(path)
        require(entry and entry[0] in ('100644', '100755') and entry[1] == 'blob',
                f'{self.commit}: expected a tracked regular file at {path}')
        return entry[0], entry[2]

    def read(self, path):
        _, object_id = self.file(path)
        return git(self.root, 'cat-file', 'blob', object_id)

    def local_input(self, path):
        if path in self.files:
            return self.file(path)
        members = sorted(name for name in self.files if name.startswith(f'{path}/'))
        require(members, f'{self.commit}: no tracked file or directory at {path}')
        return {name: self.file(name) for name in members}


def as_dict(value, label):
    require(isinstance(value, dict), f'{label}: expected a dictionary')
    return value


def as_list(value, label):
    require(isinstance(value, list), f'{label}: expected a list')
    return value


def supported_fields(value, fields, label):
    extra = set(value) - set(fields.split())
    require(not extra, f'{label}: unsupported fields {", ".join(sorted(extra))}')


def local_path(value, parent=''):
    require(isinstance(value, str), f'invalid Xcode path {value!r}')
    path = PurePosixPath(parent) / value
    require(not path.is_absolute() and '..' not in path.parts and '$' not in value and '\\' not in value
            and not value.startswith('~'), f'unsupported Xcode path {value!r}')
    return '' if path == PurePosixPath('.') else path.as_posix()


def setting_path(value):
    require(isinstance(value, str), f'invalid Xcode file setting {value!r}')
    path = re.sub(r'^\$(?:\((?:SRCROOT|SOURCE_ROOT|PROJECT_DIR)\)|\{(?:SRCROOT|SOURCE_ROOT|PROJECT_DIR)\})/', '', value)
    return local_path(path)


# Explicit settings are projected at both levels, so $(inherited) and SDK/arch
# conditions are retained. Extend the policy when introducing new input mechanisms.
SCALAR_SETTINGS = set('''
    ALWAYS_SEARCH_USER_PATHS APPLICATION_EXTENSION_API_ONLY ARCHS ONLY_ACTIVE_ARCH EXCLUDED_ARCHS
    VALID_ARCHS SDKROOT MACOSX_DEPLOYMENT_TARGET SUPPORTED_PLATFORMS BUILD_LIBRARY_FOR_DISTRIBUTION
    CODE_SIGN_STYLE CODE_SIGN_IDENTITY CODE_SIGNING_ALLOWED CODE_SIGNING_REQUIRED DEVELOPMENT_TEAM
    PROVISIONING_PROFILE PROVISIONING_PROFILE_SPECIFIER ENABLE_HARDENED_RUNTIME ENABLE_APP_SANDBOX
    ENABLE_USER_SCRIPT_SANDBOX ENABLE_STRICT_OBJC_MSGSEND ENABLE_TESTABILITY ENABLE_NS_ASSERTIONS
    COMBINE_HIDPI_IMAGES COPY_PHASE_STRIP STRIP_INSTALLED_PRODUCT STRIP_STYLE DEBUG_INFORMATION_FORMAT
    DEAD_CODE_STRIPPING SKIP_INSTALL INSTALL_PATH PRODUCT_NAME PRODUCT_BUNDLE_IDENTIFIER PRODUCT_MODULE_NAME
    EXECUTABLE_NAME LD_RUNPATH_SEARCH_PATHS BUILD_ACTIVE_RESOURCES_ONLY
    SWIFT_VERSION SWIFT_COMPILATION_MODE SWIFT_OPTIMIZATION_LEVEL SWIFT_ACTIVE_COMPILATION_CONDITIONS
    SWIFT_STRICT_CONCURRENCY SWIFT_TREAT_WARNINGS_AS_ERRORS SWIFT_EMIT_LOC_STRINGS
    GCC_C_LANGUAGE_STANDARD GCC_PREPROCESSOR_DEFINITIONS GCC_NO_COMMON_BLOCKS GCC_OPTIMIZATION_LEVEL
    CLANG_CXX_LANGUAGE_STANDARD CLANG_CXX_LIBRARY CLANG_ENABLE_MODULES CLANG_ENABLE_OBJC_ARC
    CLANG_ENABLE_OBJC_WEAK MTL_ENABLE_DEBUG_INFO MTL_FAST_MATH GENERATE_INFOPLIST_FILE
    INFOPLIST_EXPAND_BUILD_SETTINGS INFOPLIST_PREPROCESS VERSIONING_SYSTEM
'''.split())
FILE_SETTINGS = {'INFOPLIST_FILE', 'CODE_SIGN_ENTITLEMENTS'}


def material_settings(settings):
    result = {}
    for key, value in settings.items():
        name = key.partition('[')[0]
        if name in VERSION_KEYS:
            require(name == key, f'unsupported conditional version setting {key}')
            continue
        require(not VERSION_REFERENCE.search(str(value)), f'{key} uses version settings outside bundle identity')
        if name in FILE_SETTINGS:
            require(name == key, f'unsupported conditional input file setting {key}')
            result[key] = setting_path(value)
        else:
            require(name in SCALAR_SETTINGS or name.startswith(('CLANG_WARN_', 'CLANG_ANALYZER_', 'GCC_WARN_')),
                    f'unsupported Release build setting {key}; review its filter inputs before allowing it')
            if name in ('GENERATE_INFOPLIST_FILE', 'INFOPLIST_PREPROCESS', 'VERSIONING_SYSTEM'):
                require(value in ('NO', ''), f'unsupported Release build setting {key} = {value!r}')
            if name == 'INFOPLIST_EXPAND_BUILD_SETTINGS':
                require(value == 'YES', f'unsupported Release build setting {key} = {value!r}')
            result[key] = value
    return result


PHASES = {
    'PBXSourcesBuildPhase': '',
    'PBXFrameworksBuildPhase': '',
    'PBXResourcesBuildPhase': '',
    'PBXHeadersBuildPhase': '',
    'PBXCopyFilesBuildPhase': 'dstPath dstSubfolderSpec',
}


class Project:
    def __init__(self, snapshot):
        self.snapshot = snapshot
        data = json.loads(run(['/usr/bin/plutil', '-convert', 'json', '-o', '-', '--', '-'],
                              cwd=snapshot.root, data=snapshot.read(PROJECT_FILE)))
        supported_fields(data, 'archiveVersion objectVersion rootObject objects classes', PROJECT_FILE)
        require(data.get('archiveVersion') == '1' and not data.get('classes'), 'unsupported Xcode project archive')
        self.objects = as_dict(data.get('objects'), 'project objects')
        self.project = self.object(data.get('rootObject'), 'PBXProject')
        self.targets = {}
        for identifier in as_list(self.project.get('targets'), 'project targets'):
            name = self.object(identifier).get('name')
            require(isinstance(name, str) and name not in self.targets, f'invalid or duplicate Xcode target {name!r}')
            self.targets[name] = identifier
        self.parents = defaultdict(list)
        for identifier, obj in self.objects.items():
            if obj.get('isa') in ('PBXGroup', 'PBXVariantGroup'):
                for child in as_list(obj.get('children'), 'group children'):
                    self.parents[child].append(identifier)

    def object(self, identifier, *types):
        value = as_dict(self.objects.get(identifier), f'Xcode object {identifier!r}')
        require(not types or value.get('isa') in types,
                f'unsupported Xcode object type {value.get("isa")!r}; expected {" or ".join(types)}')
        return value

    def target(self, name):
        return self.object(self.targets.get(name), 'PBXNativeTarget')

    def settings(self, owner, configuration):
        configurations = self.object(owner.get('buildConfigurationList'), 'XCConfigurationList')
        entries = [self.object(entry, 'XCBuildConfiguration') for entry in
                   as_list(configurations.get('buildConfigurations'), 'build configurations')]
        matches = [entry for entry in entries if entry.get('name') == configuration]
        require(len(matches) == 1, f'expected one {configuration} build configuration')
        config = matches[0]
        supported_fields(config, 'isa name buildSettings', f'{configuration} configuration (xcconfig is unsupported)')
        return as_dict(config.get('buildSettings'), f'{configuration} build settings')

    def effective(self, target, configuration):
        return {**self.settings(self.project, configuration), **self.settings(self.target(target), configuration)}

    def app_pair(self):
        settings = self.effective('Flowlight', 'Release')
        for key in APP_KEYS:
            require(not any(setting.startswith(f'{key}[') for setting in settings),
                    f'Developer app has an unsupported conditional version setting {key}')
        return version_pair(settings, APP_KEYS, 'Developer app')

    def filter_identity(self, *, legacy=False):
        inherited = self.settings(self.project, 'Release')
        own = self.settings(self.target('FlowlightExtension'), 'Release')
        for key in (*VERSION_KEYS, *FILE_SETTINGS):
            require(not any(setting.startswith(f'{key}[') for setting in inherited.keys() | own.keys()),
                    f'unsupported conditional version or input file setting {key}')
        settings = {**inherited, **own}
        path = setting_path(settings.get('INFOPLIST_FILE'))
        info = load_plist(self.snapshot.read(path), path)
        actual_refs = tuple(info.get(key) for key in PLIST_KEYS)
        if legacy:
            require(not any(key in settings for key in FILTER_KEYS) and not any(key in own for key in APP_KEYS),
                    'historical filter has explicit version settings')
            require(actual_refs == plist_refs(APP_KEYS), 'historical filter plist must inherit the app version/build')
            pair = version_pair(settings, APP_KEYS, 'historical filter')
            require(pair == self.app_pair(), 'historical filter version/build differs from the Developer app')
        else:
            require(not any(key in inherited for key in FILTER_KEYS), 'filter version/build must be target-specific')
            pair = version_pair(own, FILTER_KEYS, 'Developer filter')
            require(actual_refs == plist_refs(FILTER_KEYS), 'Developer filter plist must use FL_FILTER_SHORT_VERSION and FL_FILTER_BUILD')
        return pair, path, info

    def ref_path(self, identifier, ancestors=()):
        require(identifier not in ancestors, 'cycle in Xcode file/group paths')
        ref = self.object(identifier, 'PBXFileReference', 'PBXGroup', 'PBXVariantGroup')
        tree = ref.get('sourceTree')
        path = ref.get('path', '')
        if tree in ('SOURCE_ROOT', 'SRCROOT', 'SDKROOT'):
            return tree if tree == 'SDKROOT' else 'repo', local_path(path)
        require(tree == '<group>', f'unsupported Xcode source tree {tree!r} for {path!r}')
        if identifier == self.project.get('mainGroup'):
            return 'repo', local_path(path)
        parents = self.parents[identifier]
        require(len(parents) == 1, f'expected one Xcode group parent for {path or identifier}')
        root, base = self.ref_path(parents[0], (*ancestors, identifier))
        return root, local_path(path, base)

    def file_reference(self, identifier, phase, *, localized=False):
        ref = self.object(identifier, 'PBXFileReference', 'PBXVariantGroup')
        origin, path = self.ref_path(identifier)
        if ref['isa'] == 'PBXVariantGroup':
            supported_fields(ref, 'isa children name path sourceTree', 'localized resource group')
            require(phase == 'PBXResourcesBuildPhase' and not localized, 'unsupported localized variant group')
            children = [self.file_reference(child, phase, localized=True) for child in ref['children']]
            return {'kind': ref['isa'], 'name': ref.get('name'), 'path': path,
                    'children': sorted(children, key=lambda child: child['path'])}
        supported_fields(ref, 'isa sourceTree path name lastKnownFileType explicitFileType includeInIndex fileEncoding '
                         'lineEnding usesTabs indentWidth tabWidth wrapsLines', 'build file reference')
        require(ref.get('path') and path, 'build file reference has no path')
        file_type = ref.get('explicitFileType', ref.get('lastKnownFileType'))
        if phase == 'PBXSourcesBuildPhase':
            require(origin == 'repo' and file_type == 'sourcecode.swift' and path.endswith('.swift'),
                    f'unsupported compiled input {path}; only standalone Swift sources are supported')
            contents = self.snapshot.file(path)
        elif origin == 'SDKROOT':
            require(phase == 'PBXFrameworksBuildPhase' and path.startswith(('System/Library/Frameworks/', 'usr/lib/')),
                    f'unsupported SDK dependency {path}')
            contents = None
        else:
            contents = self.snapshot.local_input(path)
        result = {'kind': ref['isa'], 'origin': origin, 'path': path, 'type': file_type,
                  'encoding': ref.get('fileEncoding'), 'contents': contents}
        if localized:
            result['locale'] = ref.get('name')
        return result

    def phase(self, identifier):
        phase = self.object(identifier, *PHASES)
        kind = phase['isa']
        supported_fields(phase, f'isa files name buildActionMask runOnlyForDeploymentPostprocessing {PHASES[kind]}', kind)
        files = []
        for identifier in as_list(phase.get('files'), f'{kind} files'):
            build_file = self.object(identifier, 'PBXBuildFile')
            supported_fields(build_file, 'isa fileRef settings platformFilter platformFilters', 'build phase file')
            settings = as_dict(build_file.get('settings', {}), 'build file settings')
            supported_fields(settings, 'ATTRIBUTES ASSET_TAGS', 'build file settings')
            files.append({**build_file, 'fileRef': self.file_reference(build_file.get('fileRef'), kind)})
        return {**phase, 'files': files}

    def projection(self, info_path, info):
        project = self.project
        supported_fields(project, 'isa buildConfigurationList targets minimizedProjectReferenceProxies developmentRegion '
                         'knownRegions productRefGroup projectDirPath attributes hasScannedForEncodings '
                         'projectRoot preferredProjectObjectVersion compatibilityVersion mainGroup packageReferences', 'project root')
        require(not project.get('projectDirPath') and not project.get('projectRoot'), 'unsupported external project root')
        identifier = self.targets['FlowlightExtension']
        target = self.target('FlowlightExtension')
        supported_fields(target, 'isa name productName productReference productType buildConfigurationList buildPhases '
                         'buildRules dependencies packageProductDependencies', 'Developer filter target')
        require(target.get('productType') == 'com.apple.product-type.system-extension', 'wrong Developer filter product type')
        for key in ('buildRules', 'dependencies', 'packageProductDependencies'):
            require(not target.get(key), f'unsupported Developer filter {key}')
        product = self.object(target.get('productReference'), 'PBXFileReference')
        require(product.get('sourceTree') == 'BUILT_PRODUCTS_DIR', 'unexpected Developer filter product reference')
        inherited = self.settings(project, 'Release')
        own = self.settings(target, 'Release')
        require({**inherited, **own}.get('PRODUCT_BUNDLE_IDENTIFIER') == FILTER_ID, 'wrong Developer filter bundle identifier')
        effective = {**inherited, **own}
        entitlements = setting_path(effective.get('CODE_SIGN_ENTITLEMENTS'))
        normalized_info = {key: value for key, value in info.items() if key not in PLIST_KEYS}
        require(not VERSION_REFERENCE.search(str(normalized_info)), 'filter plist uses version settings outside bundle identity')
        require(not VERSION_REFERENCE.search(str(load_plist(self.snapshot.read(entitlements), entitlements))),
                'filter entitlements use version settings')
        phases = [self.phase(phase) for phase in as_list(target.get('buildPhases'), 'filter build phases')]
        require(any(p['isa'] == 'PBXSourcesBuildPhase' and p['files'] for p in phases), 'Developer filter has no compiled inputs')
        scheme = ET.fromstring(self.snapshot.read(SCHEME_FILE))
        builds = scheme.findall('BuildAction')
        archives = scheme.findall('ArchiveAction')
        require(len(builds) == 1 and [child.tag for child in builds[0]] == ['BuildActionEntries'],
                'unsupported Developer scheme BuildAction (including script actions)')
        require(len(archives) == 1 and len(archives[0]) == 0 and archives[0].get('buildConfiguration') == 'Release',
                'unsupported Developer scheme ArchiveAction (including script actions)')
        attributes = as_dict(project.get('attributes', {}), 'project attributes')
        target_attributes = as_dict(attributes.get('TargetAttributes', {}), 'target attributes').get(identifier, {})
        return {
            'project Release settings': material_settings(inherited),
            'filter Release settings': material_settings(own),
            'filter target attributes': target_attributes,
            'filter product': product,
            'project development region': project.get('developmentRegion'),
            'filter build phases': phases,
            'filter Info.plist': (info_path, normalized_info),
            'filter entitlements': (entitlements, self.snapshot.file(entitlements)),
        }


def load_plist(data, label):
    try:
        return as_dict(plistlib.loads(data), label)
    except (plistlib.InvalidFileException, ValueError, ET.ParseError) as exc:
        raise CheckError(f'{label}: invalid plist: {exc}') from exc


def plist_refs(keys):
    return tuple(f'$({key})' for key in keys)


def validate_historical(root, head, project, bootstrap_commit):
    pair = project.app_pair()
    tag = f'v{pair[0]}'
    require(version_number(pair[0]) <= version_number(BOOTSTRAP_PAIR[0]),
            f'{tag} is newer than the historical filter bootstrap')
    require(resolve_tag(root, tag) == head, f'historical filter check requires HEAD exactly at {tag}')
    git(root, 'merge-base', '--is-ancestor', head, bootstrap_commit)
    filter_pair, _, _ = project.filter_identity(legacy=True)
    if tag == BOOTSTRAP_TAG:
        require(filter_pair == BOOTSTRAP_PAIR, f'{BOOTSTRAP_TAG} must have legacy filter {display(BOOTSTRAP_PAIR)}')
    return tag, filter_pair


def verify_transition(baseline_pair, candidate_pair, baseline_inputs, candidate_inputs):
    changed = [key for key in baseline_inputs.keys() | candidate_inputs.keys()
               if baseline_inputs.get(key) != candidate_inputs.get(key)]
    if not changed:
        require(candidate_pair == baseline_pair,
                f'unchanged Developer filter inputs require {display(baseline_pair)}, got {display(candidate_pair)}')
        return 'unchanged Developer filter inputs'
    delta = ', '.join(sorted(changed))
    require(version_number(candidate_pair[0]) >= version_number(baseline_pair[0]) and
            int(candidate_pair[1]) > int(baseline_pair[1]),
            f'changed Developer filter inputs ({delta}) require a higher build and a nondecreasing short version; '
            f'baseline {display(baseline_pair)}, candidate {display(candidate_pair)}')
    return f'changed Developer filter inputs ({delta})'


def compare(root, head, candidate, releases, *, pr=False, allow_historical=False):
    bootstrap = resolve_tag(root, BOOTSTRAP_TAG)
    app = candidate.app_pair()
    if allow_historical and version_number(app[0]) <= version_number(BOOTSTRAP_PAIR[0]):
        tag, pair = validate_historical(root, head, candidate, bootstrap)
        return f'{tag} historical Developer filter {display(pair)}'
    tag = release_baseline(releases, app[0], pr=pr)
    baseline_commit = resolve_tag(root, tag)
    git(root, 'merge-base', '--is-ancestor', baseline_commit, head)
    previous = Project(Snapshot(root, baseline_commit))
    require(previous.app_pair()[0] == tag[1:], f'{tag} disagrees with its committed app version')
    old_pair, old_path, old_info = previous.filter_identity(legacy=tag == BOOTSTRAP_TAG)
    if tag == BOOTSTRAP_TAG:
        require(old_pair == BOOTSTRAP_PAIR, f'{tag} must have legacy filter {display(BOOTSTRAP_PAIR)}')
    new_pair, new_path, new_info = candidate.filter_identity()
    outcome = verify_transition(old_pair, new_pair, previous.projection(old_path, old_info),
                                candidate.projection(new_path, new_info))
    if version_number(tag[1:]) < DMG_ONLY_SINCE <= version_number(app[0]):
        require(int(new_pair[1]) > LAST_TESTFLIGHT_FILTER_BUILD,
                f'DMG-only Developer filter build {new_pair[1]} must exceed the last TestFlight filter build '
                f'{LAST_TESTFLIGHT_FILTER_BUILD}')
    return f'{tag} {display(old_pair)} -> v{app[0]} {display(new_pair)}: {outcome}'


def expected_filter(root, head, candidate, app):
    settings = candidate.effective('FlowlightExtension', 'Release')
    if any(key in settings for key in FILTER_KEYS):
        return candidate.filter_identity()[0], FILTER_KEYS
    tag, pair = validate_historical(root, head, candidate, resolve_tag(root, BOOTSTRAP_TAG))
    require(app == pair, f'{tag}: expected historical app {display(pair)}, got {display(app)}')
    return pair, APP_KEYS


def target_settings(root, target, configuration):
    command = ['/usr/bin/xcodebuild', '-project', PROJECT, '-target', target, '-configuration', configuration,
               '-disableAutomaticPackageResolution', '-skipPackageUpdates', '-showBuildSettings', '-json']
    entries = as_list(json.loads(run(command, cwd=root)), 'xcodebuild settings')
    rows = [as_dict(entry, 'xcodebuild target') for entry in entries]
    matches = [row.get('buildSettings') for row in rows if row.get('target') == target]
    require(len(matches) == 1, f'expected exact effective settings for {target} ({configuration})')
    return as_dict(matches[0], f'{target} settings')


def check_settings(root, app, filter_pair, filter_keys):
    for target, configuration, bundle_id in TARGETS:
        settings = target_settings(root, target, configuration)
        require(settings.get('CONFIGURATION') == configuration and settings.get('PRODUCT_BUNDLE_IDENTIFIER') == bundle_id,
                f'{target}: wrong effective configuration or bundle identifier')
        keys, expected = (filter_keys, filter_pair) if target == 'FlowlightExtension' else (APP_KEYS, app)
        actual = version_pair(settings, keys, target)
        require(actual == expected, f'{target} ({configuration}) effective version/build is {display(actual)}, '
                f'expected {display(expected)}')
        value = settings.get('INFOPLIST_FILE')
        require(isinstance(value, str) and value, f'{target}: missing effective INFOPLIST_FILE')
        path = Path(value)
        if not path.is_absolute():
            path = root / setting_path(value)
        path = path.resolve()
        require(root.resolve() in path.parents, f'{target}: Info.plist is outside the repository')
        info = load_plist(path.read_bytes(), path)
        require(tuple(info.get(key) for key in PLIST_KEYS) == plist_refs(keys),
                f'{target} ({configuration}) Info.plist does not use {" and ".join(keys)}')
    return f'Effective Developer settings match app {display(app)}, Developer filter {display(filter_pair)}'


def check_bundle(path, app, filter_pair):
    contents = path / 'Contents'
    extension = contents / 'Library' / 'SystemExtensions' / f'{FILTER_ID}.systemextension'
    for label, location, bundle_id, expected in (
        ('Developer app', contents, APP_ID, app), ('embedded Developer filter', extension / 'Contents', FILTER_ID, filter_pair),
    ):
        plist = location / 'Info.plist'
        info = load_plist(plist.read_bytes(), plist)
        require(info.get('CFBundleIdentifier') == bundle_id, f'{label}: wrong bundle identifier in {plist}')
        actual = version_pair(info, PLIST_KEYS, label)
        require(actual == expected, f'{label} is {display(actual)}, expected {display(expected)}')
    return f'Developer bundle matches app {display(app)}, filter {display(filter_pair)}'


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True, dest='command')
    compare_command = commands.add_parser('compare', help='compare committed HEAD against a published Developer release')
    compare_command.add_argument('--releases', required=True, type=Path, help='JSON from gh api --paginate --slurp')
    modes = compare_command.add_mutually_exclusive_group()
    modes.add_argument('--pr', action='store_true', help='also accept a published baseline matching the app version')
    modes.add_argument('--allow-historical', action='store_true', help='verify legacy inheritance at an exact historical tag')
    compare_command.add_argument('--candidate-commit', help='read the exact PR head from a GitHub merge checkout')
    for command in ('settings', 'bundle'):
        check = commands.add_parser(command, help=f'verify {command} version/build identities')
        if command == 'bundle':
            check.add_argument('app_path', type=Path)
        check.add_argument('--app-version', required=True)
        check.add_argument('--app-build', required=True)
    args = parser.parse_args(argv)
    try:
        root = Path(git(Path.cwd(), 'rev-parse', '--show-toplevel').decode().strip())
        head = resolve_commit(root, 'HEAD')
        if args.command == 'compare' and args.candidate_commit is not None:
            require(args.pr and re.fullmatch(r'[0-9a-f]{40}', args.candidate_commit),
                    '--candidate-commit requires --pr and a full lowercase commit SHA')
            require(resolve_commit(root, 'HEAD^2') == args.candidate_commit,
                    '--candidate-commit must match the PR merge commit’s second parent')
            head = args.candidate_commit
        candidate = Project(Snapshot(root, head))
        if args.command == 'compare':
            releases = json.loads(args.releases.read_bytes())
            result = compare(root, head, candidate, releases, pr=args.pr, allow_historical=args.allow_historical)
        else:
            app = version_pair(dict(zip(APP_KEYS, (args.app_version, args.app_build))), APP_KEYS, 'expected app')
            filter_pair, filter_keys = expected_filter(root, head, candidate, app)
            if args.command == 'settings':
                result = check_settings(root, app, filter_pair, filter_keys)
            else:
                result = check_bundle(args.app_path, app, filter_pair)
        print(result)
        return 0
    except (CheckError, OSError, ValueError, ET.ParseError) as exc:
        print(f'Filter release check failed: {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
