#!/bin/sh
# UltraAudio unified installer: platform-specific, verified downloads only.
set -u
UA_PYTHON=''
for ua_candidate in python3 python2.7 python2 python; do
    if command -v "$ua_candidate" >/dev/null 2>&1 &&
       "$ua_candidate" -c 'import sys; v=sys.version_info; sys.exit(0 if ((v[0] == 2 and v >= (2, 7, 9)) or (v[0] == 3 and v >= (3, 5))) else 1)' 2>/dev/null; then
        UA_PYTHON=$ua_candidate
        break
    fi
done
if [ -z "$UA_PYTHON" ]; then
    printf '%s\n' '[ERROR] No supported Python runtime on this receiver.'
    exit 1
fi
"$UA_PYTHON" - "$@" <<'ULTRAAUDIO_INSTALL_PY'
# -*- coding: utf-8 -*-
"""UltraAudio manual GitHub update: manifest -> hash verified package -> user-confirmed dpkg/opkg.

Supports both DEB (DreamOS / dpkg) and IPK (opkg) receivers on Python 2.7 and Python 3.x.
"""
from __future__ import print_function, division

import errno
import hashlib
import io
import json
import os
import re
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

try:
    from http.client import HTTPException, IncompleteRead
    from urllib.request import Request, HTTPRedirectHandler, build_opener
    from urllib.error import HTTPError, URLError
    from urllib.parse import urlsplit
    _string_types = (str,)
    _int_types = (int,)
except ImportError:
    from httplib import HTTPException, IncompleteRead
    from urllib2 import Request, HTTPRedirectHandler, build_opener, HTTPError, URLError
    from urlparse import urlsplit
    _string_types = (str, unicode)
    _int_types = (int, long)

# Updates always use private, verified SSL contexts. Playback TLS settings
# and its compatibility cache must never affect executable package downloads.
import ssl
from os.path import isfile
try:
    from urllib.request import HTTPSHandler
except ImportError:
    from urllib2 import HTTPSHandler

BUILD_CHANNEL = None
BUILD_FAMILY = None
_VERIFY_FAMILY = None
_VERIFY_CHANNEL = None
PACKAGE_NAME = 'enigma2-plugin-extensions-ultraaudio'


def _command_available(name):
    return any(os.path.isfile(os.path.join(p, name)) and os.access(os.path.join(p, name), os.X_OK)
               for p in os.environ.get('PATH', '/usr/sbin:/usr/bin:/sbin:/bin').split(os.pathsep))


def _has_enigma2(path):
    try:
        with open(path, 'rb') as handle:
            data = handle.read().decode('utf-8', 'replace')
        return any(re.search(r'^Package:\s*enigma2\s*$', block, re.M)
                   and re.search(r'^Status:.* installed\s*$', block, re.M)
                   for block in data.split('\n\n'))
    except EnvironmentError:
        return False


def _has_package(path, name):
    try:
        with open(path, 'rb') as handle:
            data = handle.read().decode('utf-8', 'replace')
        return any(re.search(r'^Package:\s*' + re.escape(name) + r'\s*$', block, re.M)
                   and re.search(r'^Status:.* installed\s*$', block, re.M)
                   for block in data.split('\n\n'))
    except EnvironmentError:
        return False


def _is_e2pc_opkg():
    # Narrow fallback for the confirmed x86-64 OpenPLi-PC layout. Never use
    # the distro name, BUILD_CHANNEL or the presence of opkg alone as proof.
    if sys.platform != 'linux' or os.uname()[4].lower() not in ('x86_64', 'amd64'):
        return False
    expected = '/usr/local/e2/lib/enigma2/python/Plugins/Extensions/UltraAudio'
    alias = '/usr/lib/enigma2/python/Plugins/Extensions/UltraAudio'
    current = (os.path.realpath(alias) if BUILD_CHANNEL is None else
               os.path.realpath(os.path.dirname(os.path.abspath(__file__))))
    if (current != expected or os.path.realpath(alias) != expected
            or not os.path.isfile(os.path.join(expected, 'plugin.py'))):
        return False
    try:
        output = subprocess.check_output(['opkg', 'print-architecture'],
                                         stderr=subprocess.STDOUT).decode('utf-8', 'replace')
        arches = set()
        for line in output.splitlines():
            fields = line.split()
            if len(fields) == 3 and fields[0] == 'arch':
                try:
                    if int(fields[2]) > 0:
                        arches.add(fields[1])
                except ValueError:
                    pass
        # Online UltraAudio packages are Architecture: all.
        return 'all' in arches and 'x86_64' in arches
    except (EnvironmentError, subprocess.CalledProcessError):
        return False


def _detect_channel():
    deb = _command_available('dpkg') and isfile('/var/lib/dpkg/status')
    ipk = _command_available('opkg')
    if deb and ipk:
        ipk_paths = ('/var/lib/opkg/status', '/usr/lib/opkg/status',
                     '/usr/local/var/lib/opkg/status', '/usr/local/lib/opkg/status')
        deb_plugin = _has_package('/var/lib/dpkg/status', PACKAGE_NAME)
        ipk_plugin = any(_has_package(p, PACKAGE_NAME) for p in ipk_paths)
        if deb_plugin and ipk_plugin:
            raise RuntimeError('UltraAudio is registered in both DEB and IPK; resolve the duplicate registration')
        if deb_plugin != ipk_plugin:
            return 'dreamos' if deb_plugin else 'ipk'
        deb_e2 = _has_enigma2('/var/lib/dpkg/status')
        ipk_e2 = any(_has_enigma2(p) for p in ipk_paths)
        if deb_e2 != ipk_e2:
            return 'dreamos' if deb_e2 else 'ipk'
        if not deb_e2 and not ipk_e2 and _is_e2pc_opkg():
            return 'ipk'
        raise RuntimeError('Ambiguous package managers; cannot safely choose DEB or IPK')
    if deb:
        return 'dreamos'
    if ipk:
        return 'ipk'
    raise RuntimeError('No supported receiver package manager (dpkg/opkg) found')

def _channel():
    detected = _VERIFY_CHANNEL or _detect_channel()
    if BUILD_CHANNEL is not None and detected != BUILD_CHANNEL:
        raise ValueError('Installed plugin channel does not match this image; run the unified installer')
    return detected


def _model_values():
    values = []
    for path in ('/proc/stb/info/model', '/proc/stb/info/boxtype',
                 '/proc/device-tree/model', '/sys/firmware/devicetree/base/model'):
        try:
            with open(path, 'rb') as handle:
                value = handle.read(1024).decode('utf-8', 'replace')
            value = re.sub(r'[^a-z0-9]', '', value.lower())
            if value:
                values.append(value)
        except EnvironmentError:
            pass
    return values


def _detect_family():
    values = _model_values()
    aliases = ('one', 'two', 'dreamone', 'dreamtwo', 'dreamboxone', 'dreamboxtwo',
               'dreamboxoneuhd', 'dreamboxtwouhd', 'dreamoneuhd', 'dreamtwouhd')
    if any(value in aliases for value in values):
        return 'dreambox-one-two'
    if values:
        return 'standard'
    if BUILD_FAMILY is not None:
        return BUILD_FAMILY
    if os.uname()[4].lower() in ('aarch64', 'arm64'):
        raise RuntimeError('Cannot identify this receiver model; no package was selected')
    return 'standard'


def _family():
    detected = _VERIFY_FAMILY or _detect_family()
    if detected not in ('standard', 'dreambox-one-two'):
        raise ValueError('Unknown receiver family')
    if BUILD_FAMILY is not None and detected != BUILD_FAMILY:
        raise ValueError('Installed plugin family does not match this receiver; run the unified installer')
    return detected


def _manifest_name():
    if _family() == 'dreambox-one-two':
        return 'update-dreambox-deb.json' if _channel() == 'dreamos' else 'update-dreambox-ipk.json'
    return 'update-dreamos.json' if _channel() == 'dreamos' else 'update-ipk.json'


def _package_name():
    if _family() == 'dreambox-one-two':
        return 'Ultra_Audio_Dreambox_One_Two.' + ('deb' if _channel() == 'dreamos' else 'ipk')
    return 'Ultra_Audio_Final_DreamOS.deb' if _channel() == 'dreamos' else 'Ultra_Audio_Final_V1.ipk'


def _verify_package_family(control):
    found = re.search(r'^X-UltraAudio-Family:\s*(\S+)', control, re.M)
    if not found or found.group(1) != _family():
        raise ValueError('Downloaded package belongs to a different receiver family')


def _certificate_error(exc):
    reason = getattr(exc, 'reason', exc)
    return (isinstance(reason, ssl.SSLError) and
            ('CERTIFICATE_VERIFY_FAILED' in str(reason).upper() or
             'CERTIFICATE VERIFY FAILED' in str(reason).upper()))


def _verified_context(cafile=None):
    if not hasattr(ssl, 'create_default_context'):
        raise RuntimeError('Verified HTTPS needs Python 2.7.9+ or Python 3.5+ and working SSL')
    context = ssl.create_default_context(cafile=cafile)
    context.verify_mode = ssl.CERT_REQUIRED
    context.check_hostname = True
    return context


def _open_verified(request):
    # Do not import compat.https_handlers: playback may opt out of validation.
    try:
        return build_opener(_GitHubRedirect(), HTTPSHandler(context=_verified_context())).open(request, timeout=20)
    except Exception as error:
        if not _certificate_error(error):
            raise
        bundle = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'assets', 'certs', 'cacert.pem')
        if not isfile(bundle):
            # Standalone installer can reuse the CA bundle of an existing install.
            bundle = '/usr/lib/enigma2/python/Plugins/Extensions/UltraAudio/assets/certs/cacert.pem'
        if not isfile(bundle):
            raise RuntimeError('HTTPS certificate verification failed; correct the receiver clock/CA certificates and retry')
        return build_opener(_GitHubRedirect(), HTTPSHandler(context=_verified_context(bundle))).open(request, timeout=20)


_monotonic = getattr(time, 'monotonic', time.time)
try:
    _DEVNULL = subprocess.DEVNULL
except AttributeError:
    _DEVNULL = open(os.devnull, 'r+b')

_REPO = re.compile(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/[A-Za-z0-9_.-]{1,100}$')
_SHA = re.compile(r'^[0-9a-fA-F]{64}$')
_MAX_MANIFEST = 64 * 1024
_MAX_PACKAGE = 32 * 1024 * 1024
_PACKAGE_DOWNLOAD_TIMEOUT = 600
DEFAULT_REPO = 'K3bOra/UltraAudio'
_INSTALL_LOCK = threading.Lock()
_ONLINE_LOG = '/tmp/ultraaudio-online-update.log'


def _fullmatch(pat, val, flags=0):
    if hasattr(re, 'fullmatch'):
        if hasattr(pat, 'fullmatch'):
            return pat.fullmatch(val)
        return re.fullmatch(pat, val, flags)
    if hasattr(pat, 'match'):
        m = pat.match(val)
        return m if (m is not None and m.end() == len(val)) else None
    return re.match(r'(?:' + pat + r')\Z', val, flags)


def _github_https(url):
    parts = urlsplit(url)
    host = parts.hostname or ''
    if (parts.scheme != 'https' or parts.username or parts.password or parts.port
            or not (host == 'github.com' or host.endswith('.githubusercontent.com'))):
        raise ValueError('Download must use GitHub HTTPS')


class _GitHubRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        _github_https(newurl)
        return HTTPRedirectHandler.redirect_request(self, req, fp, code, msg, headers, newurl)


def normalize_repo(value):
    value = (value or '').strip()
    if value.startswith('https://github.com/'):
        value = value[len('https://github.com/'):].rstrip('/')
    if value.endswith('.git'):
        value = value[:-4]
    if not _fullmatch(_REPO, value) or '..' in value or value.startswith('.'):
        raise ValueError('GitHub repository must be owner/repo')
    return str(value)


class PackageDownloadTimeout(RuntimeError):
    pass


def _retryable_download_error(error):
    if isinstance(error, HTTPError):
        return error.code in (408, 429, 500, 502, 503, 504)
    reason = error.reason if isinstance(error, URLError) else error
    if isinstance(reason, ssl.SSLError):
        return False
    return (isinstance(reason, (socket.timeout, IncompleteRead, PackageDownloadTimeout)) or
            getattr(reason, 'errno', None) in (errno.ECONNRESET, errno.ECONNABORTED, errno.ETIMEDOUT))


def _read_https(url, limit, progress=None):
    try:
        return _read_https_once(url, limit, progress)
    except (EnvironmentError, HTTPException, PackageDownloadTimeout) as error:
        if progress is None or not _retryable_download_error(error):
            raise
        if isinstance(error, HTTPError):
            error.close()
        time.sleep(1)
        progress(0)
        return _read_https_once(url, limit, progress)


def _download_package(url, progress, purpose):
    try:
        return _read_https(url, _MAX_PACKAGE, progress)
    except (EnvironmentError, HTTPException, PackageDownloadTimeout) as error:
        raise RuntimeError('Could not download %s: %s' % (purpose, error))


def _read_https_once(url, limit, progress):
    _github_https(url)
    request = Request(url, headers={'User-Agent': 'UltraAudio-Updater', 'Cache-Control': 'no-cache'})
    response = _open_verified(request)
    try:
        _github_https(response.geturl())
        if progress is None:
            data = response.read(limit + 1)
        else:
            length = getattr(response, 'headers', {}).get('Content-Length', '')
            expected = int(length) if length and length.isdigit() else None
            if expected is not None and expected > limit:
                raise ValueError('Download exceeds size limit')
            data = bytearray()
            reader = getattr(response, 'read1', response.read)
            started, reported = _monotonic(), 0.0
            while True:
                if _monotonic() - started > _PACKAGE_DOWNLOAD_TIMEOUT:
                    raise PackageDownloadTimeout('Package download exceeded ten minutes')
                chunk = reader(min(16384, limit + 1 - len(data)))
                if not chunk:
                    break
                data.extend(chunk)
                if len(data) > limit:
                    raise ValueError('Download exceeds size limit')
                now = _monotonic()
                if now - reported >= 0.5:
                    progress(len(data))
                    reported = now
            if expected is not None and len(data) < expected:
                raise IncompleteRead(bytes(data), expected - len(data))
            progress(len(data))
            data = bytes(data)
    finally:
        response.close()
    if len(data) > limit:
        raise ValueError('Download exceeds size limit')
    return data


def _current_version():
    channel = _channel()
    commands = (['dpkg', '-s', PACKAGE_NAME],) if channel == 'dreamos' else (['opkg', 'status', PACKAGE_NAME],)
    for cmd in commands:
        try:
            data = subprocess.check_output(cmd, stderr=subprocess.STDOUT).decode('utf-8', 'replace')
            x = re.search(r'^Version:\s*(\S+)', data, re.M)
            if x:
                return x.group(1)
        except Exception:
            pass
    try:
        from . import PACKAGE_VERSION
        return PACKAGE_VERSION
    except Exception:
        return "1.0.6"


def _version_tuple(v):
    match = re.match(r'^(\d+)\.(\d+)\.(\d+)(?:[-+.]|$)', v)
    return tuple(int(x) for x in match.groups()) if match else (0, 0, 0)


def _legacy_transition(installed, target):
    return (_fullmatch(r'1\.\d+\.\d+', target) is not None
            and _fullmatch(r'2\.0\.(?:[0-9]|1[0-3])-finalv1', installed) is not None)


def _version_revision(v):
    # Compare numeric suffixes numerically (test25 > test24, radio10 > radio9).
    # DreamOS is a package channel, not an additional release revision.
    suffix = re.sub(r'^\d+\.\d+\.\d+', '', v.lower())
    suffix = re.sub(r'^[-+.]dreamos[.-]?', '', suffix)
    tokens = tuple((1, int(token)) if token.isdigit() else (0, token)
                   for token in re.findall(r'[a-z]+|[0-9]+', suffix))
    return (_version_tuple(v), tokens)


def _is_update(installed, target):
    return _legacy_transition(installed, target) or _version_revision(target) > _version_revision(installed)


def _verify_meta(repo, meta):
    if not isinstance(meta, dict):
        raise ValueError('Invalid update.json')
    channel = _channel()
    family = _family()
    if meta.get('family') != family:
        raise ValueError('Update family does not match this receiver')
    expected_format = 'deb' if channel == 'dreamos' else 'ipk'
    if meta.get('channel') != channel or meta.get('format') != expected_format:
        raise ValueError('Update channel/package format does not match this receiver')
    version = meta.get('version')
    url = meta.get('url')
    sha = meta.get('sha256')
    if not isinstance(version, _string_types) or not _fullmatch((r'\d+\.\d+\.\d+-dreamos' if channel == 'dreamos' else r'\d+\.\d+\.\d+'), version):
        raise ValueError('Invalid release version')
    if not isinstance(url, _string_types) or not isinstance(sha, _string_types) or not _fullmatch(_SHA, sha):
        raise ValueError('Manifest lacks verified package URL and SHA256')
    pr = urlsplit(url)
    path = pr.path
    prefix = '/%s/releases/download/' % repo
    if pr.scheme != 'https' or pr.hostname != 'github.com' or pr.username or pr.password or pr.port or pr.query or pr.fragment or not path.startswith(prefix):
        raise ValueError('Release must be hosted in configured GitHub repository')
    fname = path.rsplit('/', 1)[-1]
    relative = path[len(prefix):].split('/')
    if len(relative) != 2 or not _fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*', relative[0]) or '..' in relative[0]:
        raise ValueError('Invalid release tag')
    if fname != _package_name():
        raise ValueError('Unexpected update package name')
    if not isinstance(meta.get('size'), _int_types) or isinstance(meta.get('size'), bool) or not 0 < meta['size'] <= _MAX_PACKAGE:
        raise ValueError('Invalid package size')

    def notes(key):
        value = meta.get(key, '')
        if isinstance(value, list) and all(isinstance(line, _string_types) for line in value):
            value = '\n'.join(value)
        if not isinstance(value, _string_types):
            raise ValueError('Invalid release notes')
        return value.replace('\r\n', '\n').replace('\r', '\n')

    return {'family': family, 'channel': channel, 'format': expected_format, 'version': str(version), 'url': str(url), 'sha256': str(sha).lower(), 'size': meta.get('size'), 'repo': repo,
            'notes': notes('notes'), 'notes_ar': notes('notes_ar')}


def check(repo=DEFAULT_REPO):
    repo = normalize_repo(repo)
    filename = _manifest_name()
    manifest = 'https://github.com/%s/releases/latest/download/%s' % (repo, filename)
    try:
        data = _read_https(manifest, _MAX_MANIFEST)
    except HTTPError as error:
        if error.code != 404:
            raise
        data = _read_https('https://raw.githubusercontent.com/%s/main/%s' % (repo, filename), _MAX_MANIFEST)
    meta = _verify_meta(repo, json.loads(data.decode('utf-8')))
    if not _is_update(_current_version(), meta['version']):
        return None
    return meta


_XZ_MAGIC = b'\xfd7zXZ\x00'


def _unxz(body):
    """Python 2.7's tarfile cannot open .xz members; use lzma if present, else an image tool (xz/xzcat/busybox)."""
    try:
        import lzma
        return lzma.decompress(body)
    except ImportError:
        pass
    for cmd in (['xz', '-dc'], ['xzcat'], ['unxz', '-c'], ['busybox', 'xzcat']):
        try:
            proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            out = proc.communicate(body)[0]
        except (EnvironmentError, ValueError):
            continue
        if proc.returncode == 0 and out:
            return out
    raise ValueError('xz-compressed package cannot be read on this image (no xz/lzma support)')


def _ipk_control(payload):
    if payload[:8] != b'!<arch>\n':
        raise ValueError('Downloaded file is not a valid DEB/IPK archive')
    offset, members = 8, {}
    while offset < len(payload):
        header = payload[offset:offset + 60]
        if len(header) != 60 or header[-2:] != b'`\n':
            raise ValueError('Malformed archive header')
        size = int(header[48:58].strip())
        name = header[:16].decode('ascii').strip().rstrip('/')
        if size < 0 or name in members:
            raise ValueError('Malformed or duplicate archive member')
        offset += 60
        body = payload[offset:offset + size]
        if len(body) != size:
            raise ValueError('Truncated archive')
        members[name] = body
        offset += size + size % 2
    if offset != len(payload) or members.get('debian-binary') != b'2.0\n':
        raise ValueError('Invalid package format marker')
    controls = [name for name in members if name in ('control.tar.gz', 'control.tar.xz', 'control.tar')]
    if len(controls) != 1 or not any(name in members for name in ('data.tar.gz', 'data.tar.xz', 'data.tar')):
        raise ValueError('Archive control/data member is missing or ambiguous')
    body = members[controls[0]]
    if body[:6] == _XZ_MAGIC and sys.version_info[0] < 3:
        body = _unxz(body)
    with tarfile.open(fileobj=io.BytesIO(body), mode='r:*') as archive:
        matches = [item for item in archive if item.name in ('control', './control')]
        if len(matches) != 1 or not matches[0].isfile() or matches[0].size > 16384:
            raise ValueError('Archive lacks valid control file')
        return archive.extractfile(matches[0]).read().decode('utf-8')


def _emit(progress, percent, stage):
    if progress is not None:
        progress(percent, stage)


def _log_tail(path):
    try:
        with open(path, 'rb') as handle:
            handle.seek(0, os.SEEK_END)
            handle.seek(max(0, handle.tell() - 16384))
            return handle.read().decode('utf-8', 'replace')
    except EnvironmentError:  # IOError on Python 2
        return ''


def _run_logged(args, env, timeout, progress, finishing=False):
    percent = 90 if finishing else 80
    stage = 'Checking required components...' if finishing else 'Installing package...'
    with open(_ONLINE_LOG, 'ab', buffering=0) as output:
        process = subprocess.Popen(args, stdin=_DEVNULL, stdout=output,
                                   stderr=subprocess.STDOUT, env=env, close_fds=True)
        started, reported = _monotonic(), 0.0
        while process.poll() is None:
            now = _monotonic()
            if now - started > timeout:
                process.terminate()
                deadline = _monotonic() + 5.0
                while process.poll() is None and _monotonic() < deadline:
                    time.sleep(0.1)
                if process.poll() is None:
                    process.kill()
                    process.wait()
                raise RuntimeError('Installation timed out. Log: ' + _ONLINE_LOG)
            if now - reported >= 1:
                tail = _log_tail(_ONLINE_LOG)
                if finishing and 'Required components verified.' in tail:
                    percent, stage = 98, 'Finishing update...'
                elif not finishing and ('Configuring enigma2-plugin-extensions-ultraaudio' in tail or 'Setting up enigma2-plugin-extensions-ultraaudio' in tail):
                    percent, stage = 85, 'Configuring plugin...'
                elif not finishing and ('Upgrading enigma2-plugin-extensions-ultraaudio' in tail or 'Unpacking enigma2-plugin-extensions-ultraaudio' in tail):
                    stage = 'Replacing installed plugin...'
                _emit(progress, percent, stage)
                reported = now
            time.sleep(0.2)
        if process.returncode:
            raise RuntimeError('Installation failed. Log: %s\n%s' % (_ONLINE_LOG, _log_tail(_ONLINE_LOG)[-600:]))
        if not finishing:
            _emit(progress, 85, 'Plugin installed successfully.')


def _verify_payload(meta, payload):
    if meta.get('size') and len(payload) != meta['size']:
        raise ValueError('Package size mismatch')
    if hashlib.sha256(payload).hexdigest() != meta['sha256']:
        raise ValueError('SHA256 verification failed')
    control = _ipk_control(payload)
    _verify_package_family(control)
    pkg = re.search(r'^Package:\s*(\S+)', control, re.M)
    version = re.search(r'^Version:\s*(\S+)', control, re.M)
    if not pkg or pkg.group(1) != 'enigma2-plugin-extensions-ultraaudio':
        raise ValueError('Wrong package in update')
    if not version or version.group(1) != meta['version']:
        raise ValueError('Version mismatch between package and manifest')
    architecture = re.search(r'^Architecture:\s*(\S+)', control, re.M)
    if not architecture or architecture.group(1) != 'all':
        raise ValueError('Wrong package architecture')


def _previous_metadata(repo, installed):
    # A local preview retains the previous official release as its recoverable base.
    match = _fullmatch(r'(\d+\.\d+\.\d+)(?:\+uapreview\d+)?(?:-dreamos)?', installed)
    if not match:
        raise ValueError('Cannot identify a verified previous UltraAudio release')
    version = match.group(1)
    expected = version + ('-dreamos' if _channel() == 'dreamos' else '')
    repositories = [repo] if repo == DEFAULT_REPO else [DEFAULT_REPO, repo]
    for previous_repo in repositories:
        prefix = 'https://github.com/%s/releases/download/v%s/' % (previous_repo, version)
        try:
            data = _read_https(prefix + _manifest_name(), _MAX_MANIFEST)
        except HTTPError as error:
            if error.code != 404:
                raise
            continue
        meta = _verify_meta(previous_repo, json.loads(data.decode('utf-8')))
        if meta['version'] != expected or meta['url'] != prefix + _package_name():
            raise ValueError('Previous package does not match the installed UltraAudio release')
        return meta
    raise ValueError('Cannot find the verified previous release. No packages were replaced.')


def _save_previous(recovery, root, repo, installed, progress):
    from . import diskbackup, store
    _emit(progress, 76, 'Saving a recovery point...')
    previous = _previous_metadata(repo, installed)
    payload = _download_package(previous['url'], lambda size: None, 'the recovery package')
    _verify_payload(previous, payload)
    recovery.save(root, store.DATA_DIR, previous, payload, diskbackup.volumes(), store._lock)


def install_verified(meta, progress=None):
    if not _INSTALL_LOCK.acquire(False):
        raise RuntimeError('Another UltraAudio update is already running')
    try:
        return _install_verified(meta, progress)
    finally:
        _INSTALL_LOCK.release()


def _install_verified(meta, progress):
    from . import store, update_recovery as recovery
    meta = _verify_meta(normalize_repo(meta['repo']), meta)
    root = recovery.root_for(store.DATA_DIR)
    with recovery.recovery_lock(root):
        return _install_with_recovery(meta, progress, recovery, root)


def _install_with_recovery(meta, progress, recovery, root):
    installed = _current_version()
    if not _is_update(installed, meta['version']):
        raise ValueError('Update is not newer than the installed version')
    recovery.require_space('/tmp', meta['size'] + recovery.RESERVE)
    _emit(progress, 1, 'Downloading update...')

    def downloaded(size):
        percent = max(1, min(70, int(70 * size / meta['size']))) if meta.get('size') else 1
        _emit(progress, percent, 'Downloading update...')
    payload = _download_package(meta['url'], downloaded, 'the update package')
    _emit(progress, 70, 'Download complete.')
    _emit(progress, 75, 'Verifying package...')
    _verify_payload(meta, payload)
    use_dpkg = _channel() == 'dreamos'
    suffix = '.deb' if use_dpkg else '.ipk'
    fd, path = tempfile.mkstemp(prefix='ultraaudio_verified_', suffix=suffix, dir='/tmp')
    try:
        with os.fdopen(fd, 'wb') as f:
            f.write(payload)
        del payload
        _save_previous(recovery, root, meta['repo'], installed, progress)
        # Allow room for package-manager bookkeeping and replacing installed files.
        recovery.require_space(os.path.dirname(os.path.abspath(__file__)),
                               max(recovery.RESERVE, meta['size'] // 2))
        if use_dpkg:
            args = ['dpkg', '--refuse-downgrade', '-i', path]
        else:
            args = ['opkg', 'install']
            if _legacy_transition(installed, meta['version']):
                args.append('--force-downgrade')
            args.append(path)
        env = dict(os.environ, ULTRAAUDIO_ONLINE_UPDATE='1', DEBIAN_FRONTEND='noninteractive')
        with open(_ONLINE_LOG, 'wb'):
            pass
        _emit(progress, 80, 'Installing package...')
        try:
            _run_logged(args, env, 600, progress)
            stat = os.stat(path)
            signature = '%d:%d:%d:%d' % (stat.st_dev, stat.st_ino, stat.st_size, int(stat.st_mtime))
            finish = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'finish_install.sh')
            _emit(progress, 90, 'Checking required components...')
            _run_logged(['/bin/sh', finish, path, signature], env, 1260, progress, finishing=True)
        except (OSError, RuntimeError) as error:
            raise RuntimeError('%s\nRecovery saved: %s' % (error, os.path.join(root, 'recover.sh')))
        _emit(progress, 100, 'Update complete. Restarting the interface...')
        return meta['version']
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass



def _installed_parallel_dreamos():
    """Distinguish future parallel 1.0.23/24 from the old DreamOS numbering."""
    import errno
    path = '/usr/lib/enigma2/python/Plugins/Extensions/UltraAudio/__init__.py'
    try:
        with open(path, 'rb') as handle:
            source = handle.read(16385)
    except EnvironmentError as error:
        if error.errno == errno.ENOENT:
            return False
        raise
    if len(source) > 16384:
        raise ValueError('Installed version metadata is unexpectedly large')
    import ast
    tree = ast.parse(source)
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'VERSION_SCHEME' for t in node.targets):
            if ast.literal_eval(node.value) != 'parallel-v1':
                raise ValueError('Unrecognized installed numbering scheme')
            return True
    return False


def _dreamos_numbering_transition(channel, installed, target):
    # Exact, one-time rebase only. New online updates keep normal version order.
    return (channel == 'dreamos' and target in ('1.0.13-dreamos', '1.0.14-dreamos', '1.0.15-dreamos', '1.0.16-dreamos', '1.0.17-dreamos', '1.0.18-dreamos', '1.0.19-dreamos', '1.0.20-dreamos', '1.0.21-dreamos', '1.0.22-dreamos')
            and installed in ('1.0.23-dreamos', '1.0.24-dreamos')
            and not _installed_parallel_dreamos())


def _receiver_python_major():
    try:
        pids = subprocess.check_output(['pidof', 'enigma2']).decode('ascii').split()
        for pid in pids:
            if not pid.isdigit():
                continue
            with open('/proc/%s/maps' % pid, 'rb') as handle:
                found = re.search(br'libpython([23])\.', handle.read())
            if found:
                return int(found.group(1))
    except (EnvironmentError, subprocess.CalledProcessError):
        pass
    return sys.version_info[0]


def installer_main(argv):
    global _VERIFY_CHANNEL, _VERIFY_FAMILY
    verify = '--verify-only' in argv
    families = [arg for arg in argv if arg.startswith('--family=')]
    options = [arg for arg in argv if arg.startswith('--platform=')]
    if (len(options) > 1 or len(families) > 1 or any(arg != '--verify-only' and arg not in options + families for arg in argv)
            or ((options or families) and not verify) or argv.count('--verify-only') > 1):
        raise ValueError('Supported options: --verify-only [--platform=ipk|dreamos] [--family=standard|dreambox-one-two]')
    if options:
        _VERIFY_CHANNEL = options[0].split('=', 1)[1]
        if _VERIFY_CHANNEL not in ('ipk', 'dreamos'):
            raise ValueError('Unknown verification platform')
    if families:
        _VERIFY_FAMILY = families[0].split('=', 1)[1]
        if _VERIFY_FAMILY not in ('standard', 'dreambox-one-two'):
            raise ValueError('Unknown verification family')
    channel = _channel()
    family = _family()
    if sys.version_info < (2, 7) or (sys.version_info[0] == 3 and sys.version_info < (3, 5)):
        raise RuntimeError('Python 2.7.9+ (DreamOS) or Python 3.5+ is required')
    if channel == 'ipk' and _receiver_python_major() < 3:
        raise RuntimeError('The IPK requires a Python 3 Enigma2 image; no package was installed')
    print('\nUltra Audio Final V1 - Ahmed L-HadarY')
    print('[PLATFORM] ' + ('DreamOS / DEB' if channel == 'dreamos' else 'Enigma2 / IPK'))
    print('[FAMILY] ' + family)
    filename = _manifest_name()
    print('[1/4] Reading verified platform metadata...')
    url = 'https://github.com/%s/releases/latest/download/%s' % (DEFAULT_REPO, filename)
    meta = _verify_meta(DEFAULT_REPO, json.loads(_read_https(url, _MAX_MANIFEST).decode('utf-8')))
    print('[2/4] Downloading and verifying ' + meta['format'].upper() + '...')
    reported = [0.0]

    def progress(size):
        now = _monotonic()
        if now - reported[0] >= 2 or size == meta['size']:
            print('[DOWNLOAD] %d%%' % min(100, 100 * size // meta['size']))
            sys.stdout.flush()
            reported[0] = now
    payload = _download_package(meta['url'], progress, 'the update package')
    if len(payload) != meta['size'] or hashlib.sha256(payload).hexdigest() != meta['sha256']:
        raise ValueError('Package size or SHA256 verification failed')
    control = _ipk_control(payload)
    _verify_package_family(control)
    for key, value in [('Package', PACKAGE_NAME), ('Version', meta['version']), ('Architecture', 'all')]:
        found = re.search(r'^' + key + r':\s*(\S+)', control, re.M)
        if not found or found.group(1) != value:
            raise ValueError('Unexpected package ' + key)
    print('[VERIFIED] ' + meta['version'])
    if verify:
        print('[OK] Verification only; no installation performed.')
        return
    if os.geteuid() != 0:
        raise RuntimeError('Run this installer as root on the receiver')
    if not _command_available('enigma2'):
        raise RuntimeError('Enigma2 receiver required; no package was installed')
    command = ['dpkg', '-s', PACKAGE_NAME] if channel == 'dreamos' else ['opkg', 'status', PACKAGE_NAME]
    try:
        status = subprocess.check_output(command, stderr=subprocess.STDOUT).decode('utf-8', 'replace')
    except subprocess.CalledProcessError:
        status = ''
    found = re.search(r'^Version:\s*(\S+)', status, re.M)
    installed = found.group(1) if found else ''
    rebase = _dreamos_numbering_transition(channel, installed, meta['version'])
    if installed and not rebase and not _legacy_transition(installed, meta['version']):
        if _version_tuple(installed) == (0, 0, 0) or _version_revision(installed) > _version_revision(meta['version']):
            raise ValueError('Newer or unrecognized installed version; downgrade refused')
    if installed == meta['version'] and ('X-UltraAudio-Family: ' + family) in status and re.search(r'^Status:.* installed\s*$', status, re.M):
        print('[OK] This version is already installed.')
        return
    print('[3/4] Refreshing image package lists...')
    refresh = ['apt-get', 'update'] if channel == 'dreamos' else ['opkg', 'update']
    if not _command_available(refresh[0]):
        raise RuntimeError('Required image package manager is missing: ' + refresh[0])
    if subprocess.call(refresh):
        print('[WARN] Some image feeds did not refresh; using available lists.')
    fd, path = tempfile.mkstemp(prefix='ultraaudio_verified_', suffix='.' + meta['format'], dir='/tmp')
    try:
        with os.fdopen(fd, 'wb') as handle:
            handle.write(payload)
        args = ['dpkg', '--force-downgrade' if rebase else '--refuse-downgrade', '-i', path] if channel == 'dreamos' else ['opkg', 'install', path]
        if channel == 'ipk' and installed == meta['version']:
            args.insert(2, '--force-reinstall')
        if rebase:
            print('[MIGRATION] Moving legacy DreamOS numbering to parallel version ' + meta['version'] + '.')
        if channel == 'ipk' and _legacy_transition(installed, meta['version']):
            args.insert(2, '--force-downgrade')
        env = dict(os.environ, ULTRAAUDIO_ONLINE_UPDATE='1', ULTRAAUDIO_FEED_UPDATED='1', DEBIAN_FRONTEND='noninteractive')
        print('[4/4] Installing ' + meta['format'].upper() + ' and checking components...')
        if subprocess.call(args, env=env):
            raise RuntimeError('Package installation failed; review package manager output above')
        stat = os.stat(path)
        signature = '%d:%d:%d:%d' % (stat.st_dev, stat.st_ino, stat.st_size, int(stat.st_mtime))
        finish = '/usr/lib/enigma2/python/Plugins/Extensions/UltraAudio/finish_install.sh'
        finish_env = dict(env)
        finish_env.pop('ULTRAAUDIO_ONLINE_UPDATE', None)
        if subprocess.call(['/bin/sh', finish, path, signature], env=finish_env):
            raise RuntimeError('Component checks failed; review /tmp/ultraaudio-install.log')
        print('[OK] Installation and component checks completed.')
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


if __name__ == '__main__':
    try:
        installer_main(sys.argv[1:])
    except Exception as error:
        print('[ERROR] ' + str(error), file=sys.stderr)
        sys.exit(1)

ULTRAAUDIO_INSTALL_PY
ua_result=$?
case "$0" in /tmp/ultraaudio_install.sh) rm -f -- "$0" ;; esac
exit "$ua_result"
