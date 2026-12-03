"""校验手工生成的 OpenStep 工程、源文件引用、共享 Scheme 和 Info.plist。"""
from pathlib import Path
import json
import plistlib
import re
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
project_file = ROOT / "ios/BluOpen.xcodeproj/project.pbxproj"
text = project_file.read_text(encoding="utf-8")
tokens = re.findall(r'"(?:\\.|[^"\\])*"|[A-Za-z0-9_./$<>+\-]+|[{}()=;,]', re.sub(r'//[^\n]*', '', text))
position = 0


def take(expected=None):
    global position
    token = tokens[position]
    position += 1
    if expected is not None:
        assert token == expected, (expected, token)
    return token


def parse():
    token = take()
    if token == '{':
        result = {}
        while tokens[position] != '}':
            key = take()
            take('=')
            result[key] = parse()
            take(';')
        take('}')
        return result
    if token == '(':
        result = []
        while tokens[position] != ')':
            result.append(parse())
            if tokens[position] == ',': take(',')
        take(')')
        return result
    return json.loads(token) if token.startswith('"') else token


project = parse()
assert position == len(tokens)
objects = project['objects']
root = objects[project['rootObject']]
assert root['isa'] == 'PBXProject'
assert len(root['targets']) == 2
sources = set()


def walk(group_id, path):
    group = objects[group_id]
    path = path / group.get('path', '')
    for child_id in group['children']:
        child = objects[child_id]
        if child['isa'] == 'PBXGroup':
            walk(child_id, path)
        elif child.get('sourceTree') != 'BUILT_PRODUCTS_DIR':
            file = path / child['path']
            if child.get('lastKnownFileType') == 'folder.assetcatalog':
                assert file.is_dir(), f'Missing asset catalog: {file}'
            else:
                assert file.is_file(), f'Missing source: {file}'
            if file.suffix == '.swift': sources.add(child_id)


walk(root['mainGroup'], ROOT / 'ios')
used_sources = set()
for target_id in root['targets']:
    target = objects[target_id]
    assert objects[target['productReference']]['isa'] == 'PBXFileReference'
    for phase_id in target['buildPhases']:
        phase = objects[phase_id]
        if phase['isa'] == 'PBXSourcesBuildPhase':
            for build_id in phase['files']:
                ref = objects[build_id]['fileRef']
                assert ref in sources
                used_sources.add(ref)
assert used_sources == sources
scheme = ET.parse(ROOT / 'ios/BluOpen.xcodeproj/xcshareddata/xcschemes/BluOpen.xcscheme')
for item in scheme.findall('.//BuildableReference'):
    assert item.attrib['BlueprintIdentifier'] in root['targets']
with (ROOT / 'ios/BluOpen/Info.plist').open('rb') as f:
    info = plistlib.load(f)
assert info['NSBluetoothAlwaysUsageDescription']
assert info['CFBundlePackageType'] == 'APPL'
print(f'PASS: project parsed; {len(root["targets"])} targets, {len(sources)} Swift source references; scheme and Info.plist valid')
