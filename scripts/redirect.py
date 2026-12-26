# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Update only the existing installer redirect. Manual checks never write."""
from http.client import HTTPSConnection
import json
import os
import re

PHASE = 'http_request_dynamic_redirect'
MATCH = '(http.host eq "tswg.mcosta.it" and http.request.uri.path eq "/install.sh")'
BASE = 'https://github.com/marcocosta97/tswg-openwrt/releases/download/'


def cloudflare(path, body=None):
    zone = os.environ['CLOUDFLARE_ZONE_ID']
    token = os.environ['CLOUDFLARE_API_TOKEN']
    if not re.fullmatch('[a-f0-9]{32}', zone) or not token:
        raise ValueError('Set CLOUDFLARE_ZONE_ID and CLOUDFLARE_API_TOKEN in GitHub Actions')
    connection = HTTPSConnection('api.cloudflare.com', timeout=20)
    try:
        connection.request('GET' if body is None else 'PATCH', f'/client/v4/zones/{zone}/rulesets/{path}',
                           None if body is None else json.dumps(body),
                           {'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json'})
        response = connection.getresponse()
        if response.status != 200:
            raise RuntimeError(f'Cloudflare returned HTTP {response.status}')
        data = json.load(response)
        if not data['success']:
            raise RuntimeError('Cloudflare rejected the request')
        return data['result']
    finally:
        connection.close()


def installer_rule(ruleset):
    matches = [r for r in ruleset['rules'] if r['expression'] == MATCH]
    if ruleset['phase'] != PHASE or len(matches) != 1 or matches[0]['action'] != 'redirect':
        raise ValueError('Expected exactly one redirect matching ' + MATCH)
    rule = matches[0]
    params = rule['action_parameters']['from_value']
    if (params['status_code'] != 302 or params.get('preserve_query_string') or
            not params['target_url'].get('value', '').startswith(BASE)):
        raise ValueError('Unexpected installer redirect settings')
    return rule


def update(tag=None):
    ruleset = cloudflare(f'phases/{PHASE}/entrypoint')
    rule = installer_rule(ruleset)
    if tag is None:
        print('Installer redirect found. Read-only check passed.')
        return
    if not re.fullmatch(r'v[0-9][A-Za-z0-9._-]*', tag):
        raise ValueError('Invalid release tag')
    target = BASE + tag + '/install.sh'
    if rule['enabled'] and rule['action_parameters']['from_value']['target_url']['value'] == target:
        print('Installer redirect is already current.')
        return
    body = {k: rule[k] for k in ('ref', 'action', 'expression') if k in rule}
    body.update(description='tswg-openwrt installer', enabled=True, action_parameters={
        'from_value': {'status_code': 302, 'preserve_query_string': False, 'target_url': {'value': target}}
    })
    result = cloudflare(f"{ruleset['id']}/rules/{rule['id']}", body)
    saved = installer_rule(result)
    if not saved['enabled'] or saved['action_parameters']['from_value']['target_url']['value'] != target:
        raise RuntimeError('Cloudflare did not confirm the installer redirect')
    print('Installer redirect updated to ' + target)


if __name__ == '__main__':
    update(os.environ['RELEASE_TAG'] if os.environ['GITHUB_EVENT_NAME'] == 'release' else None)
