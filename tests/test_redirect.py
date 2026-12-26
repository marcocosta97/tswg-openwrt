# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
from copy import deepcopy
from unittest import TestCase
from unittest.mock import patch

from scripts import redirect


class RedirectTest(TestCase):
    def setUp(self):
        self.rule = {
            'id': 'installer', 'ref': 'stable', 'enabled': False, 'action': 'redirect',
            'expression': redirect.MATCH,
            'action_parameters': {'from_value': {
                'status_code': 302, 'preserve_query_string': False,
                'target_url': {'value': redirect.BASE + 'v0.1.0-alpha.1/install.sh'},
            }},
        }
        self.ruleset = {'id': 'zone-rules', 'phase': redirect.PHASE,
                        'rules': [{'expression': 'other'}, self.rule]}
        api = patch.object(redirect, 'cloudflare', return_value=self.ruleset)
        self.api = api.start()
        self.addCleanup(api.stop)

    def test_manual_check_never_writes(self):
        redirect.update()
        self.api.assert_called_once_with('phases/http_request_dynamic_redirect/entrypoint')

    def test_publish_and_retry(self):
        def request(path, body=None):
            if body is not None:
                self.assertEqual(path, 'zone-rules/rules/installer')
                self.assertEqual(body['ref'], 'stable')
                self.rule.update(body)
            return self.ruleset

        self.api.side_effect = request
        for tag in ('v0.1.0-alpha.1', 'v0.1.0'):
            redirect.update(tag)
            self.assertTrue(self.rule['enabled'])
            value = self.rule['action_parameters']['from_value']
            self.assertEqual(value['target_url']['value'], redirect.BASE + tag + '/install.sh')
            redirect.update(tag)
        self.assertEqual(self.api.call_count, 6)

    def test_refuse_ambiguous_or_unexpected_rule(self):
        for change in ({'expression': 'true'}, {'action': 'block'}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                redirect.installer_rule(dict(self.ruleset, rules=[dict(self.rule, **change)]))
        with self.assertRaises(ValueError):
            redirect.update('../other')
        self.ruleset['rules'].append(deepcopy(self.rule))
        with self.assertRaises(ValueError):
            redirect.update('v0.1.0')
        self.assertTrue(all(len(call.args) == 1 for call in self.api.call_args_list))
