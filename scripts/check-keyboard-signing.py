"""Verify the signed IUA host and extensions before deploying. Pass a device name for an additional profile check."""
import datetime
import json
from pathlib import Path
import plistlib
import subprocess
import sys


def run(*args):
    return subprocess.check_output(args, stderr=subprocess.PIPE)


def check(condition, reason):
    if not condition:
        raise SystemExit(reason)


def verify(app, device=None):
    run('codesign', '--verify', '--deep', '--strict', str(app))
    group = 'group.site.izumedonabe.IUA.dev.shared'
    key = 'com.apple.security.application-groups'
    teams = set()
    shared_devices = None
    for name, suffix in [('', ''), ('IUAKeyboard', '.Keyboard'), ('IUALiveActivityExtension', '.LiveActivity')]:
        path = app / 'PlugIns' / (name + '.appex') if name else app
        info = plistlib.loads((path / 'Info.plist').read_bytes())
        signed = plistlib.loads(run('codesign', '-d', '--entitlements', ':-', str(path)))
        profile = plistlib.loads(run('security', 'cms', '-D', '-i', str(path / 'embedded.mobileprovision')))
        entitlement = profile['Entitlements']
        team = profile['TeamIdentifier'][0]
        teams.add(team)
        check(profile['ExpirationDate'] > datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None), 'expired profile')
        check(signed['com.apple.developer.team-identifier'] == team, 'team mismatch')
        check(info['CFBundleIdentifier'] == 'site.izumedonabe.IUA.dev' + suffix, 'bundle mismatch')
        check(signed['application-identifier'] == entitlement['application-identifier'] == team + '.' + info['CFBundleIdentifier'], 'id mismatch')
        if suffix != '.LiveActivity':
            check(signed.get(key) == [group] and group in entitlement.get(key, []), 'missing or mismatched App Group')
        else:
            check(group not in signed.get(key, []), 'unexpected keyboard access by widget')
        if suffix == '.Keyboard':
            ext = info['NSExtension']
            check(ext['NSExtensionAttributes']['RequestsOpenAccess'] is True, 'expected open access for App Group ack')
            check(ext['NSExtensionPointIdentifier'] == 'com.apple.keyboard-service', 'not a keyboard')
        devices = set(profile['ProvisionedDevices'])
        shared_devices = devices if shared_devices is None else devices & shared_devices
        print(path.name, 'OK, expires', profile['ExpirationDate'], 'UTC')
    check(len(teams) == 1 and shared_devices, 'no common team/device')
    if device:
        details = json.loads(run('xcrun', 'devicectl', 'device', 'info', 'details', '--device', device, '--timeout', '12', '--json-output', '-'))
        check(details['result']['hardwareProperties']['udid'] in shared_devices, 'device not provisioned')
    print('Signing OK. Shared group verified. RequestsOpenAccess=true declared in keyboard Info.plist (runtime grant still controlled by iOS Settings).')


if __name__ == '__main__':
    if len(sys.argv) not in (2, 3):
        raise SystemExit('usage: check-keyboard-signing.py IUA.app [device]')
    try:
        verify(Path(sys.argv[1]), *sys.argv[2:])
    except subprocess.CalledProcessError as error:
        reason = error.stderr.decode(errors='replace').strip().splitlines()
        raise SystemExit(f'{error.cmd[0]} failed ({error.returncode}). ' + (reason[0] if reason else 'Check device connection and signing.')) from None
