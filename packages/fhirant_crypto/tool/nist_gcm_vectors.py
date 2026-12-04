"""Writes test/fixtures/nist_gcm_256.json from NIST CAVP's GCM test vectors.

Source: https://csrc.nist.gov/CSRC/media/Projects/Cryptographic-Algorithm-Validation-Program/documents/mac/gcmtestvectors.zip
(downloaded 2026-12-03). Unzip it, then:

    python3 -I tool/nist_gcm_vectors.py <dir with gcmEncryptExtIV256.rsp and gcmDecrypt256.rsp>

Keeps every AES-256 case with a 96-bit IV and a 128-bit tag, the only form
fhirant uses; decrypt cases marked FAIL are kept as must-fail.
"""
import json
import os
import sys


def cases(path):
    section = {}
    case = None
    with open(path) as f:
        for raw in f:
            line = raw.strip()
            if line.startswith('[') and '=' in line:
                k, v = line[1:-1].split('=')
                section[k.strip()] = int(v)
                continue
            if line.startswith('Count'):
                case = dict(section)
                continue
            if case is None:
                continue
            if line == 'FAIL':
                case['fail'] = True
            elif '=' in line:
                k, v = (s.strip() for s in line.split('=', 1))
                case[k] = v
            elif line == '' and 'Key' in case:
                yield case
                case = None
    if case and 'Key' in case:
        yield case


def keep(c):
    return c['Keylen'] == 256 and c['IVlen'] == 96 and c['Taglen'] == 128


def main(folder):
    out = []
    for name, kind in (('gcmEncryptExtIV256.rsp', 'encrypt'), ('gcmDecrypt256.rsp', 'decrypt')):
        n = 0
        for c in cases(os.path.join(folder, name)):
            if not keep(c):
                continue
            out.append({
                'file': name,
                'key': c['Key'], 'iv': c['IV'], 'aad': c.get('AAD', ''),
                'ct': c.get('CT', ''), 'tag': c['Tag'],
                'pt': None if c.get('fail') else c.get('PT', ''),
            })
            n += 1
        print(f'{name}: {n} cases', flush=True)
    path = 'test/fixtures/nist_gcm_256.json'
    with open(path, 'w') as f:
        json.dump(out, f, indent=0)
    fails = sum(1 for c in out if c['pt'] is None)
    print(f'wrote {path}: {len(out)} cases, {fails} must fail', flush=True)


if __name__ == '__main__':
    main(sys.argv[1])
