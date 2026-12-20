#!/usr/bin/env python3
"""Writes assets/fhir_spec/fhirant-extensions.ndjson: the StructureDefinitions
of the extensions fhirant itself writes.

Each is built from an HL7 R4B extension definition of the same shape, read
from the shipped assets/fhir_spec/extension-definitions.ndjson, so the
snapshot carries exactly the elements, constraints and base cardinalities
HL7's own publisher wrote. Only what differs is replaced: identity, wording,
context, cardinality, value type and the fixed url. HL7-only metadata
(work group, maturity, RIM mappings, contact) is dropped.

Model: familymemberhistory-patient-record (a simple extension, one value,
no sub-extensions).

Run from packages/fhirant_server: python3 tool/make_own_extension_definitions.py
Then check with HL7's validator: tool/own_extensions_2026-12-16/hl7/run.sh
"""

import copy
import json
import sys

SPEC = 'assets/fhir_spec/extension-definitions.ndjson'
OUT = 'assets/fhir_spec/fhirant-extensions.ndjson'
MODEL = 'http://hl7.org/fhir/StructureDefinition/familymemberhistory-patient-record'
BASE = 'http://fhirfli.dev/fhirant/StructureDefinition/'
VERSION = '1.0.0'
DATE = '2026-12-20'

OURS = [
    {
        'id': 'subscription-consecutive-failures',
        'name': 'SubscriptionConsecutiveFailures',
        'title': 'Consecutive failed deliveries',
        'short': 'Failed deliveries in a row',
        'description': (
            'How many notifications in a row this server failed to deliver '
            'on this Subscription; absent when none has failed. Written by '
            'the server, never the client: one the client sends is removed '
            'when the Subscription is saved, and the next delivery that '
            'succeeds removes the server\'s. Each failure sets the status to error; at the '
            'server\'s limit it sets it to off and stops trying. R4 has no '
            'element for the count: Subscription.error holds only the last '
            'error, as text.'
        ),
        'type': [{'code': 'integer'}],
        'context': 'Subscription',
    },
    {
        'id': 'subscription-compartment',
        'name': 'SubscriptionCompartment',
        'title': 'Patient compartment of the criteria',
        'short': 'Patient whose records the criteria may match',
        'description': (
            'The patient compartment the criteria are confined to: the one '
            'patient whose records the creator could search when the '
            'Subscription was saved. Written by the server from the '
            'creator\'s access on every save, never by the client. Absent '
            'when the creator\'s access was not confined to one patient. '
            'R4B subscription.html 2.46.6, Managing Subscriptions and Errors: '
            '"The criteria '
            'are subject to the same limitations as the client that created '
            'it, such as access to patient compartments etc."'
        ),
        'type': [
            {
                'code': 'Reference',
                'targetProfile': ['http://hl7.org/fhir/StructureDefinition/Patient'],
            }
        ],
        'context': 'Subscription',
    },
    # Grey 2026-12-19: each server keeps, on the versions it stores, when
    # and by whom a version was saved where it was first saved (a phone);
    # meta.lastUpdated is the storing server's own (R4B
    # resource-definitions.html, Meta.lastUpdated, read 2026-12-19: "The
    # server / resource manager sets this value; what a client provides is
    # irrelevant."). fhirant_db lib/db/local_save.dart.
    {
        'id': 'local-saved-at',
        'name': 'LocalSavedAt',
        'title': 'When this version was first saved',
        'short': 'When saved where it was first saved',
        'description': (
            'When this version was saved on the device or server where it '
            'was first saved (a phone, before it reached this server). '
            'meta.lastUpdated is when this server stored it. Written by the '
            'server, from a sync only; one any other client sends is '
            'removed when the resource is saved. Absent: saved on this '
            'server, at meta.lastUpdated. A phone never carries it.'
        ),
        'type': [{'code': 'instant'}],
        'context': 'Meta',
    },
    {
        'id': 'local-saved-by',
        'name': 'LocalSavedBy',
        'title': 'Who first saved this version',
        'short': 'Person who saved it where it was first saved',
        'description': (
            'The person who saved this version where it was first saved, '
            'by their person id. Written by the server, from a sync only, '
            'with local-saved-at; absent when not known.'
        ),
        'type': [{'code': 'uri'}],
        'context': 'Meta',
    },
    {
        'id': 'local-sent-copy',
        'name': 'LocalSentCopy',
        'title': 'A version kept as it was sent',
        'short': 'A version kept as sent, not the record as it stood',
        'description': (
            'Marks a version a server kept as a phone or server below sent '
            'it, when the record it kept from it differs (a merge, or a '
            'later save that won): history, not the record as it stood. '
            'Written by the server, from a sync only; always true.'
        ),
        'type': [{'code': 'boolean'}],
        'context': 'Meta',
    },
    # Grey 2026-12-20: a save time more than five minutes ahead of the
    # storing server's clock is kept as it was, with this mark, in place of
    # 0 (1970): it counts as 0 in a clash, and every server can still tell
    # the version is the same save. fhirant_db lib/db/local_save.dart.
    {
        'id': 'local-clock-ahead',
        'name': 'LocalClockAhead',
        'title': 'Save time ahead of the server clock',
        'short': 'local-saved-at was ahead of the storing clock',
        'description': (
            'Marks a local-saved-at time that was more than five minutes '
            'ahead of the clock of the server that stored the version. The '
            'time is kept as sent; it counts as no time when two edits '
            'clash, so a clock running fast wins no clash. Written by the '
            'server, from a sync only, with local-saved-at; always true.'
        ),
        'type': [{'code': 'boolean'}],
        'context': 'Meta',
    },
]


def model():
    with open(SPEC, encoding='utf-8') as f:
        for line in f:
            if line.strip():
                r = json.loads(line)
                if r.get('url') == MODEL:
                    return r
    sys.exit(f'model {MODEL} not found in {SPEC}')


def build(m, ours):
    url = BASE + ours['id']
    sd = {
        'resourceType': 'StructureDefinition',
        'id': 'fhirant-' + ours['id'],
        'url': url,
        'version': VERSION,
        'name': ours['name'],
        'title': ours['title'],
        'status': 'active',
        'experimental': False,
        'date': DATE,
        'publisher': 'FHIRant',
        'description': ours['description'],
        'fhirVersion': m['fhirVersion'],
        'kind': m['kind'],
        'abstract': m['abstract'],
        'context': [{'type': 'element', 'expression': ours['context']}],
        'type': m['type'],
        'baseDefinition': m['baseDefinition'],
        'derivation': m['derivation'],
    }

    def edit(elements):
        out = []
        for e in copy.deepcopy(elements):
            e.pop('mapping', None)
            if e['path'] == 'Extension':
                e['short'] = ours['short']
                e['definition'] = ours['description']
                e['max'] = '1'
            elif e['path'] == 'Extension.url':
                e['fixedUri'] = url
            elif e['path'] == 'Extension.value[x]':
                e['type'] = copy.deepcopy(ours['type'])
            out.append(e)
        return out

    sd['snapshot'] = {'element': edit(m['snapshot']['element'])}
    sd['differential'] = {'element': edit(m['differential']['element'])}
    return sd


def main():
    m = model()
    with open(OUT, 'w', encoding='utf-8') as f:
        for ours in OURS:
            f.write(json.dumps(build(m, ours), ensure_ascii=False,
                               separators=(',', ':')) + '\n')
            f.flush()
            print('wrote', BASE + ours['id'], flush=True)


if __name__ == '__main__':
    main()
