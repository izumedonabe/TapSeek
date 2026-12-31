"""Build the regular IUA app without the optional keyboard or its App Group."""
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile


def standard_project(source):
    project = json.loads(subprocess.check_output(
        ['plutil', '-convert', 'json', '-o', '-', str(source / 'project.pbxproj')]))
    objects = project['objects']
    targets = objects[project['rootObject']]['targets']
    host, = [objects[key] for key in targets if objects[key]['name'] == 'IUA']
    keyboard, = [key for key in targets if objects[key]['name'] == 'IUAKeyboard']
    targets.remove(keyboard)
    product = objects[keyboard]['productReference']
    host['dependencies'] = [key for key in host['dependencies'] if objects[key]['target'] != keyboard]
    for key in host['buildPhases']:
        phase = objects[key]
        if phase['isa'] == 'PBXCopyFilesBuildPhase':
            phase['files'] = [item for item in phase['files'] if objects[item]['fileRef'] != product]
    for key in objects[host['buildConfigurationList']]['buildConfigurations']:
        settings = objects[key]['buildSettings']
        if settings.get('CODE_SIGN_ENTITLEMENTS') != 'Shared/Keyboard.entitlements':
            raise ValueError('Review the new host entitlements before excluding the keyboard.')
        del settings['CODE_SIGN_ENTITLEMENTS']
    return plistlib.dumps(project)


def main():
    root = Path(__file__).resolve().parents[1]
    source = root / 'ios/IUA.xcodeproj'
    scheme = Path('xcshareddata/xcschemes/IUA.xcscheme')
    # A sibling project keeps relative paths intact and leaves the open project untouched.
    with tempfile.TemporaryDirectory(dir=source.parent, prefix='IUAStandard-', suffix='.xcodeproj') as name:
        temp = Path(name)
        (temp / 'project.pbxproj').write_bytes(standard_project(source))
        (temp / scheme).parent.mkdir(parents=True)
        (temp / scheme).write_text((source / scheme).read_text().replace(source.name, temp.name))
        return subprocess.call(['xcodebuild', '-project', str(temp), '-scheme', 'IUA',
                                '-derivedDataPath', str(root / '.cache/standard'), *sys.argv[1:]])


if __name__ == '__main__':
    sys.exit(main())
