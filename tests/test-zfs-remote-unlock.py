#!/usr/bin/env python3
# test-zfs-remote-unlock.py — Unit tests for usr/sbin/zfs-remote-unlock.
#
# Usage: python3 tests/test-zfs-remote-unlock.py [-v]
#
# Needs no root, pool or network: 'clevis' and 'zfs' are replaced by fake
# executables on PATH that log their arguments and stdin.  If 'clevis' and
# 'jose' are installed, an extra test runs the real 'clevis decrypt' against
# tests/fake-tang.py.

import importlib.machinery
import importlib.util
import json
import logging
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

# Do not leave a __pycache__ in usr/sbin, which would be packaged.
sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, '..', 'usr', 'sbin', 'zfs-remote-unlock')
FAKE_TANG = os.path.join(HERE, 'fake-tang.py')


def load_script():
    """Import the script as a module without opening its root-owned logfile."""
    loader = importlib.machinery.SourceFileLoader('zfs_remote_unlock', SCRIPT)
    spec = importlib.util.spec_from_loader('zfs_remote_unlock', loader)
    module = importlib.util.module_from_spec(spec)
    with mock.patch('logging.FileHandler', lambda *a, **k: logging.NullHandler()):
        loader.exec_module(module)
    return module


zru = load_script()


def write_exe(path, body):
    with open(path, 'w') as f:
        f.write('#!/bin/sh\n' + body)
    os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='zru-test-')
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bin = os.path.join(self.tmp, 'bin')
        self.keys = os.path.join(self.tmp, 'remote-keys')
        os.mkdir(self.bin)
        os.mkdir(self.keys)
        self.log = os.path.join(self.tmp, 'calls.log')
        # Never wait between retries.
        p = mock.patch.object(zru.time, 'sleep')
        self.sleep = p.start()
        self.addCleanup(p.stop)
        p = mock.patch.dict(os.environ, {'PATH': self.bin + os.pathsep + os.environ['PATH'],
                                         'CALLS': self.log, 'STATE': self.tmp})
        p.start()
        self.addCleanup(p.stop)
        p = mock.patch.object(zru, 'META_DIR', self.keys)
        p.start()
        self.addCleanup(p.stop)
        logging.disable(logging.CRITICAL)
        self.addCleanup(logging.disable, logging.NOTSET)
        self.fake_systemd()

    def fake_systemd(self, start_rc=0):
        # Always installed so the tests never reach the real systemd.
        # systemd-escape -p maps '/' to '-' (enough for these names).
        write_exe(os.path.join(self.bin, 'systemd-escape'),
                  'shift; echo "$1" | tr / -\n')
        write_exe(os.path.join(self.bin, 'systemctl'), f'''
echo "systemctl $*" >> "$CALLS"
[ "$1" = start ] && exit {start_rc}
exit 0
''')

    def fake_zfs(self, load_rc=0):
        # Logs "zfs <args> stdin=<stdin>" for load-key, "zfs <args>" otherwise.
        write_exe(os.path.join(self.bin, 'zfs'), f'''
if [ "$1" = load-key ]; then
    echo "zfs $* stdin=$(cat)" >> "$CALLS"
    exit {load_rc}
fi
echo "zfs $*" >> "$CALLS"
''')

    def fake_clevis(self, fail_times=0, output='tangsecret', rc_fail=1):
        # Fails the first fail_times calls (stderr "unreachable"), then prints
        # output.  Every call logs "clevis <args> stdin=<stdin>".
        write_exe(os.path.join(self.bin, 'clevis'), f'''
in=$(cat)
echo "clevis $* stdin=$in" >> "$CALLS"
n=$(cat "$STATE/clevis.n" 2>/dev/null || echo 0)
n=$((n + 1)); echo $n > "$STATE/clevis.n"
if [ $n -le {fail_times} ]; then echo "unreachable" >&2; exit {rc_fail}; fi
printf '%s' '{output}'
''')

    @staticmethod
    def unlocked(dataset, key):
        unit = 'zfs-load-key@' + dataset.replace('/', '-') + '.service'
        return [f'zfs load-key {dataset} stdin={key}',
                f'systemctl reset-failed {unit}',
                f'systemctl start --no-block {unit}',
                f'zfs mount {dataset}']

    def calls(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log) as f:
            return f.read().splitlines()

    def write_cfg(self, name, data):
        path = os.path.join(self.keys, name + '.json')
        with open(path, 'w') as f:
            json.dump(data, f)
        return path

    def write_jwe(self, name, content='eyJhbGciOi.fake.jwe'):
        path = os.path.join(self.keys, name + '.jwe')
        with open(path, 'w') as f:
            f.write(content + '\n')
        return path

    def run_main(self):
        with self.assertRaises(SystemExit) as cm:
            zru.main()
            raise SystemExit(0)
        return cm.exception.code or 0


class LoadConfigTests(Base):
    def test_tang_config(self):
        path = self.write_cfg('p_ds', {'dataset': 'p/ds', 'method': 'tang',
                                       'url': 'http://tang:7500', 'jwe': '/x/p_ds.jwe',
                                       'network_timeout': 30})
        cfg = zru.load_config(path)
        self.assertEqual(cfg['method'], 'tang')
        self.assertEqual(cfg['dataset'], 'p/ds')
        self.assertEqual(cfg['url'], 'http://tang:7500')
        self.assertEqual(cfg['jwe'], '/x/p_ds.jwe')
        self.assertEqual(cfg['network_timeout'], 30)
        self.assertEqual(cfg['decrypt_passphrase'], '')
        self.assertFalse(cfg['insecure'])

    def test_tang_url_is_optional(self):
        path = self.write_cfg('a', {'dataset': 'p/ds', 'method': 'tang', 'jwe': '/x.jwe'})
        self.assertEqual(zru.load_config(path)['url'], '')

    def test_tang_requires_jwe(self):
        path = self.write_cfg('a', {'dataset': 'p/ds', 'method': 'tang', 'url': 'http://t'})
        with self.assertRaises(KeyError):
            zru.load_config(path)

    def test_https_is_default_method(self):
        # Configs written before Tang support have no 'method' key.
        path = self.write_cfg('a', {'dataset': 'p/ds', 'url': 'https://k/key',
                                    'insecure': True, 'decrypt_passphrase': 'pw'})
        cfg = zru.load_config(path)
        self.assertEqual(cfg['method'], 'https')
        self.assertEqual(cfg['url'], 'https://k/key')
        self.assertEqual(cfg['jwe'], '')
        self.assertTrue(cfg['insecure'])
        self.assertEqual(cfg['decrypt_passphrase'], 'pw')
        self.assertEqual(cfg['network_timeout'], 60)

    def test_https_requires_url(self):
        path = self.write_cfg('a', {'dataset': 'p/ds'})
        with self.assertRaises(KeyError):
            zru.load_config(path)

    def test_unknown_method_rejected(self):
        path = self.write_cfg('a', {'dataset': 'p/ds', 'method': 'nfc', 'url': 'x'})
        with self.assertRaisesRegex(ValueError, 'unknown method'):
            zru.load_config(path)

    def test_requires_dataset(self):
        path = self.write_cfg('a', {'method': 'tang', 'jwe': '/x.jwe'})
        with self.assertRaises(KeyError):
            zru.load_config(path)

    def test_network_timeout_clamped(self):
        for given, want in ((1, 10), (10, 10), (120, 120), (600, 600), (9999, 600)):
            path = self.write_cfg('a', {'dataset': 'p/ds', 'method': 'tang', 'jwe': '/x',
                                        'network_timeout': given})
            self.assertEqual(zru.load_config(path)['network_timeout'], want, given)

    def test_null_decrypt_passphrase(self):
        path = self.write_cfg('a', {'dataset': 'p/ds', 'url': 'https://k',
                                    'decrypt_passphrase': None})
        self.assertEqual(zru.load_config(path)['decrypt_passphrase'], '')


class TangDecryptTests(Base):
    def test_success_passes_jwe_on_stdin(self):
        self.fake_clevis(output='s3cret')
        jwe = self.write_jwe('a', 'header.key.iv.ct.tag')
        self.assertEqual(zru.tang_decrypt(jwe, 60), b's3cret')
        self.assertEqual(self.calls(), ['clevis decrypt stdin=header.key.iv.ct.tag'])
        self.sleep.assert_not_called()

    def test_retries_until_reachable(self):
        self.fake_clevis(fail_times=2, output='s3cret')
        jwe = self.write_jwe('a')
        self.assertEqual(zru.tang_decrypt(jwe, 60), b's3cret')
        self.assertEqual(len(self.calls()), 3)
        self.assertEqual(self.sleep.call_count, 2)
        self.sleep.assert_called_with(zru.NETWORK_RETRY_DELAY)

    def test_gives_up_after_network_timeout(self):
        self.fake_clevis(fail_times=1000)
        jwe = self.write_jwe('a')
        with self.assertRaisesRegex(RuntimeError, 'clevis decrypt failed: unreachable'):
            zru.tang_decrypt(jwe, 30)
        retries = 30 // zru.NETWORK_RETRY_DELAY
        self.assertEqual(len(self.calls()), retries)
        # No sleep after the last attempt.
        self.assertEqual(self.sleep.call_count, retries - 1)

    def test_at_least_one_attempt(self):
        self.fake_clevis(fail_times=1000)
        jwe = self.write_jwe('a')
        with self.assertRaises(RuntimeError):
            zru.tang_decrypt(jwe, 1)
        self.assertEqual(len(self.calls()), 1)

    def test_empty_output_is_failure(self):
        # rc 0 but no key: must not be handed to zfs load-key as an empty key.
        self.fake_clevis(output='')
        jwe = self.write_jwe('a')
        with self.assertRaisesRegex(RuntimeError, 'rc=0'):
            zru.tang_decrypt(jwe, 10)

    def test_missing_jwe_file(self):
        self.fake_clevis()
        with self.assertRaises(FileNotFoundError):
            zru.tang_decrypt(os.path.join(self.keys, 'nope.jwe'), 10)
        self.assertEqual(self.calls(), [])


class MainTests(Base):
    def tang_cfg(self, name, dataset):
        jwe = self.write_jwe(name)
        self.write_cfg(name, {'dataset': dataset, 'method': 'tang',
                              'url': 'http://tang', 'jwe': jwe, 'network_timeout': 10})

    def test_no_directory(self):
        shutil.rmtree(self.keys)
        self.assertEqual(self.run_main(), 0)

    def test_no_configs(self):
        self.write_jwe('orphan')  # a JWE alone is not a config
        self.fake_clevis()
        self.assertEqual(self.run_main(), 0)
        self.assertEqual(self.calls(), [])

    def test_tang_unlock_loads_key_and_mounts(self):
        self.fake_clevis(output='tangsecret')
        self.fake_zfs()
        self.tang_cfg('pool_enc', 'pool/enc')
        self.assertEqual(self.run_main(), 0)
        self.assertEqual(self.calls(), ['clevis decrypt stdin=eyJhbGciOi.fake.jwe',
                                        *self.unlocked('pool/enc', 'tangsecret')])

    def test_tang_decrypt_failure_skips_load(self):
        self.fake_clevis(fail_times=1000)
        self.fake_zfs()
        self.tang_cfg('pool_enc', 'pool/enc')
        self.assertEqual(self.run_main(), 1)
        self.assertFalse(any(c.startswith('zfs') for c in self.calls()))

    def test_tang_wrong_key_fails(self):
        self.fake_clevis(output='stale')
        self.fake_zfs(load_rc=255)
        self.tang_cfg('pool_enc', 'pool/enc')
        self.assertEqual(self.run_main(), 1)
        self.assertNotIn('zfs mount pool/enc', self.calls())
        self.assertFalse(any(c.startswith('systemctl') for c in self.calls()))

    def test_load_key_unit_started_before_mount(self):
        # The .mount unit is BindsTo= the load-key unit: if that unit is not
        # active (or starting) when the dataset is mounted, systemd unmounts it.
        # The start must not block: at boot the unit is ordered after us.
        self.fake_clevis(output='k')
        self.fake_zfs()
        self.tang_cfg('pool_a_b', 'pool/a/b')
        self.assertEqual(self.run_main(), 0)
        calls = self.calls()
        start = calls.index('systemctl start --no-block zfs-load-key@pool-a-b.service')
        self.assertLess(calls.index('zfs load-key pool/a/b stdin=k'), start)
        self.assertLess(start, calls.index('zfs mount pool/a/b'))

    def test_load_key_unit_start_failure_still_mounts(self):
        self.fake_systemd(start_rc=5)
        self.fake_clevis(output='k')
        self.fake_zfs()
        self.tang_cfg('a', 'p/a')
        self.assertEqual(self.run_main(), 0)
        self.assertIn('zfs mount p/a', self.calls())

    def test_tang_missing_jwe_reported(self):
        self.fake_clevis()
        self.fake_zfs()
        self.write_cfg('pool_enc', {'dataset': 'pool/enc', 'method': 'tang',
                                    'jwe': os.path.join(self.keys, 'gone.jwe')})
        self.assertEqual(self.run_main(), 1)
        self.assertEqual(self.calls(), [])

    def test_tang_never_uses_decrypt_passphrase(self):
        # decrypt_passphrase belongs to the HTTPS method; a Tang key is
        # used as decrypted by Clevis.
        self.fake_clevis(output='tangsecret')
        self.fake_zfs()
        jwe = self.write_jwe('a')
        self.write_cfg('a', {'dataset': 'p/a', 'method': 'tang', 'jwe': jwe})
        self.assertEqual(self.run_main(), 0)
        self.assertIn('zfs load-key p/a stdin=tangsecret', self.calls())

    def test_one_failure_does_not_stop_others(self):
        # a: bad JSON, b: unknown method, c: Tang OK.  Processed in name order.
        with open(os.path.join(self.keys, 'a.json'), 'w') as f:
            f.write('{not json')
        self.write_cfg('b', {'dataset': 'p/b', 'method': 'bogus'})
        self.tang_cfg('c', 'p/c')
        self.fake_clevis(output='k')
        self.fake_zfs()
        self.assertEqual(self.run_main(), 1)
        self.assertEqual(self.calls(), ['clevis decrypt stdin=eyJhbGciOi.fake.jwe',
                                        *self.unlocked('p/c', 'k')])

    def test_https_and_tang_together(self):
        self.write_cfg('a_https', {'dataset': 'p/h', 'url': 'https://k/key'})
        self.tang_cfg('b_tang', 'p/t')
        self.fake_clevis(output='tk')
        self.fake_zfs()
        with mock.patch.object(zru, 'fetch_key', return_value=b'hk') as fetch:
            self.assertEqual(self.run_main(), 0)
        fetch.assert_called_once_with('https://k/key', False, 60)
        self.assertEqual(self.calls(), [*self.unlocked('p/h', 'hk'),
                                        'clevis decrypt stdin=eyJhbGciOi.fake.jwe',
                                        *self.unlocked('p/t', 'tk')])

    def test_https_does_not_call_clevis(self):
        self.write_cfg('a', {'dataset': 'p/h', 'url': 'https://k/key', 'insecure': True,
                             'network_timeout': 20})
        self.fake_clevis()
        self.fake_zfs()
        with mock.patch.object(zru, 'fetch_key', return_value=b'hk') as fetch:
            self.assertEqual(self.run_main(), 0)
        fetch.assert_called_once_with('https://k/key', True, 20)
        self.assertFalse(any(c.startswith('clevis') for c in self.calls()))


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


@unittest.skipUnless(shutil.which('clevis') and shutil.which('jose'),
                     'clevis and jose are not installed')
class RealClevisTests(unittest.TestCase):
    """End to end with the real 'clevis decrypt' and tests/fake-tang.py."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='zru-tang-')
        self.addCleanup(shutil.rmtree, self.tmp)
        self.port = free_port()
        self.url = f'http://127.0.0.1:{self.port}'
        self.start_tang()
        logging.disable(logging.CRITICAL)
        self.addCleanup(logging.disable, logging.NOTSET)
        p = mock.patch.object(zru.time, 'sleep')
        p.start()
        self.addCleanup(p.stop)

    def start_tang(self):
        self.tang = subprocess.Popen([sys.executable, FAKE_TANG,
                                      os.path.join(self.tmp, 'tang'), str(self.port)],
                                     stdout=subprocess.PIPE, text=True)
        self.addCleanup(self.stop_tang)
        self.thp = self.tang.stdout.readline().strip()
        self.assertTrue(self.thp, 'fake-tang did not start')

    def stop_tang(self):
        if self.tang.poll() is None:
            self.tang.terminate()
            self.tang.wait(10)
        self.tang.stdout.close()

    def encrypt(self, secret):
        cfg = json.dumps({'url': self.url, 'thp': self.thp})
        jwe = subprocess.run(['clevis', 'encrypt', 'tang', cfg], input=secret.encode(),
                             capture_output=True, check=True).stdout
        path = os.path.join(self.tmp, 'ds.jwe')
        with open(path, 'wb') as f:
            f.write(jwe + b'\n')  # the RPC stores it with a trailing newline
        return path

    def test_round_trip(self):
        path = self.encrypt('Correct Horse!')
        self.assertEqual(zru.tang_decrypt(path, 10), b'Correct Horse!')

    def test_fails_when_tang_down(self):
        path = self.encrypt('Correct Horse!')
        self.stop_tang()
        start = time.monotonic()
        with self.assertRaisesRegex(RuntimeError, 'clevis decrypt failed'):
            zru.tang_decrypt(path, 10)
        self.assertLess(time.monotonic() - start, 30)


if __name__ == '__main__':
    unittest.main()
