import io
import json
import unittest
from unittest.mock import patch

import window_activation_trace as trace


class WindowActivationTraceTests(unittest.TestCase):
    def test_nested_signposts_clip_to_trial_without_double_charging_or_cross_pid_joins(self):
        def event(kind, ticks, pid=17, update=False):
            subsystem, category, name = list(trace.SIGNPOSTS)[int(update)]
            return json.dumps(dict(processID=pid, subsystem=subsystem, category=category, signpostName=name,
                                   signpostIdentifier=1, signpostType=kind, machTimestamp=ticks))

        # Timebase 2:1, with 10 ticks asleep before the run. The outer commit spans 10–50 ms.
        clock = [2, 1, 2, 1, 11, 60000000, 30000000, 30000010]
        pairs = trace.intervals([event('end', 11), event('begin', 5000010), event('begin', 10000010),
                                 event('begin', 11000010, update=True), event('end', 12000010, pid=99),
                                 event('end', 13000010, update=True), event('end', 15000010),
                                 event('end', 25000010), event('begin', 28000010)], 17, clock)
        self.assertEqual(trace.overlap(pairs['commit'], 15000000, 45000000), (30, 2))
        self.assertEqual(trace.overlap(pairs['update'], 15000000, 45000000), (4, 1))
        self.assertEqual(trace.overlap(pairs['commit'], 50000000, 60000000), (None, None))

    def test_join_redacts_unexpected_fields_and_keeps_zero_distinct_from_missing(self):
        row = dict.fromkeys(trace.TIMES, 9000000)
        row.update(trial=0, failure=0, t0=1000000, clock=[1] * 8, layouts=[0], pid=12, secret='private')
        joined = trace.sample(row, {}, 'floor')
        self.assertEqual(joined['glyph_ms'], 8)
        self.assertEqual(joined['layout_count'], 0)
        self.assertIsNone(joined['commit_ms'])
        self.assertEqual(joined['missing']['commit_ms'], 'no_pair')
        self.assertNotIn('private', json.dumps(joined))
        self.assertNotIn('pid', joined)
        row.update(failure=9, glyph=None, layouts=None)
        joined = trace.sample(row, {}, 'floor-probes-off')
        self.assertIsNone(joined['glyph_ms'])
        self.assertEqual(joined['missing']['layouts'], 'probes_off')
        self.assertEqual(trace.stats([joined])['failures'], 1)
        self.assertEqual(trace.stats([joined])['glyph_ms']['missing'], 1)

    def test_quantiles_and_decision_boundaries(self):
        self.assertEqual(trace.quantiles([None] + list(range(20, 0, -1))),
                         {'p50': 10.5, 'p95': 19, 'max': 20, 'missing': 1})
        self.assertIsNone(trace.quantiles([None])['p95'])
        self.assertEqual(trace.decision(500, 200, 100, True),
                         {'closure': .75, 'raw': .60, 'decision': 'open_a2'})
        for proposed, outcome in [(201, 'chrome'), (400, 'chrome'), (401, 'stop')]:
            self.assertEqual(trace.decision(500, proposed, 100, True)['decision'], outcome)
        for eager in [None, 0, 99, 100]:
            self.assertEqual(trace.decision(eager, 50, 100, True)['decision'], 'inconclusive')

    @staticmethod
    def reveal_sample(cell, index, expose=50, content=10, glyph=90):
        def at(ms):
            return (1 + ms) * 1_000_000
        return trace.sample(dict(trial=index, failure=0, t0=at(0), td=at(1), tw=at(2), tk=at(expose + 1),
                                 dispatch=at(expose + 2), accepted=at(expose + 3), expose=at(expose),
                                 visible=at(expose + content), glyph=at(expose + glyph),
                                 layouts=None if cell == 'bare-reveal' else [0] * 57,
                                 clock=[1, 1, at(0), at(0), at(0), at(1000), at(1000), at(1000)]), {}, cell)

    @staticmethod
    def campaign():
        def launch(cell):
            rows = []
            dock = dict(effect='scale', separate_tiles=True, reduce_motion=False, started_ms=123)
            if cell == 'bare-reveal':
                return dict(cell=cell, samples=[WindowActivationTraceTests.reveal_sample(cell, i, expose=350) for i in range(30)],
                            evidence=dict(scene='bare', isolated=True), dock=dock)
            for index in range(10):
                if cell in trace.REVEALS:
                    rows.append(WindowActivationTraceTests.reveal_sample(cell, index))
                    continue
                row = dict.fromkeys(trace.TIMES, 1000000)
                row.update(trial=index, failure=0, t0=1000000, clock=[1] * 8, layouts=[0] * (1 if cell == 'floor' else 57),
                           glyph=1000000 * {'floor': 101, 'eager': 501, 'fresh': 200}[cell])
                rows.append(trace.sample(row, {}, cell))
            def chrome():
                return dict(identifier='Main', visible=True, count=3, **{'class': 'NSToolbar'}, items=[
                    {'id': 'Title', 'class': 'NSToolbarItem', 'view': 'TitleView', 'placement': 'principal', 'title': True},
                    {'id': 'Guide', 'class': 'NSToolbarItem', 'placement': 'automatic'},
                    {'id': 'Server', 'class': 'NSToolbarItem', 'placement': 'automatic'}],
                    accessories=[{'class': 'AgentModeTitlebarAccessoryViewController'}])
            n = 1 if cell == 'floor' else 57
            evidence = dict(scene='normal', isolated=True, live=n, sidebars=n, failure=0,
                            details={'floor': 1, 'eager': 57, 'fresh': 1, 'eager-reveal': 57, 'fresh-reveal': 2}[cell],
                            toolbar_substitute=False, sparkle_substitute=False, accessory_substitute=False,
                            windows=[chrome() for _ in range(n)])
            return dict(cell=cell, samples=rows, evidence=evidence, dock=dock if cell in trace.REVEALS else None)

        order = 'floor eager fresh eager fresh floor fresh floor eager bare-reveal'.split()
        return [launch(c) for c in order + ['eager-reveal'] * 3 + ['fresh-reveal'] * 3]

    def test_preflight_requires_three_realized_sidebars_and_retains_the_failed_predicate(self):
        evidence = self.campaign()[0]['evidence']
        evidence.update(scene='hosted', live=3, eligible=2, sidebars=3, details=1, predicate='passed')
        self.assertEqual(trace.preflight('preflight-fresh', evidence)['evidence']['details'], 1)
        with self.assertRaises(ValueError):
            trace.preflight('preflight-eager', evidence)
        evidence.update(sidebars=2, details=3)
        with self.assertRaises(ValueError):
            trace.preflight('preflight-eager', evidence)
        evidence.update(failure=12, predicate='sidebar', private='omitted')
        window = evidence['windows'][0]
        window['accessories'][0].update(layout=1, label='omitted')
        for item in window['items']:
            item.update(view='View', title=False, label='omitted')
        stream = io.StringIO('unrelated\nRPCE_WINDOW57_CENSUS ' + json.dumps(evidence))
        with patch.object(trace.Path, 'open', return_value=stream):
            result = trace.preflight('preflight-eager', trace.census('suite.log'))
        self.assertNotIn('omitted', json.dumps(result))
        self.assertEqual(result['evidence']['predicate'], 'sidebar')
        self.assertEqual(result['evidence']['failure'], 12)

    def test_hosted_only_or_absent_chrome_never_qualifies_even_with_a_large_measured_gain(self):
        runs = self.campaign()
        for run in runs:
            run['evidence']['scene'] = 'hosted'
        for missing in [False, True]:
            if missing:
                for run in runs:
                    for window in run['evidence'].get('windows', []):
                        window.update(items=[], count=0, identifier='')
            result = trace.report(runs)
            self.assertEqual(result['decision'], 'inconclusive')
            self.assertFalse(result['rollout_target_met'])
        for run in runs:
            run['evidence']['scene'] = 'normal'
        self.assertEqual(trace.report(runs)['decision'], 'inconclusive')

    def test_normal_scene_requires_actual_contrast_and_complete_unsubstituted_chrome(self):
        for missing in ('isolated', 'live', 'details', 'sparkle_substitute', 'accessory_substitute', 'toolbar_substitute'):
            runs = self.campaign()
            del runs[2]['evidence'][missing]
            self.assertEqual(trace.report(runs)['decision'], 'inconclusive', missing)
        for changed in (dict(details=57), dict(live=56), dict(failure=1), dict(sparkle_substitute=True),
                        dict(toolbar_substitute=True), dict(accessory_substitute=True)):
            runs = self.campaign()
            runs[2]['evidence'].update(changed)
            self.assertEqual(trace.report(runs)['decision'], 'inconclusive', changed)
        runs = self.campaign()
        runs[1]['evidence']['windows'][-1]['accessories'] = []
        self.assertEqual(trace.report(runs)['decision'], 'inconclusive')

    def test_bare_is_a_same_session_control_not_a_percentile_to_subtract(self):
        runs = self.campaign()
        result = trace.report(runs)
        self.assertEqual(result['warm_reveal']['bare-reveal']['status'], 'control')
        self.assertEqual(result['pooled']['bare-reveal']['glyph_ms']['p95'], 440)
        self.assertEqual(result['pooled']['eager-reveal']['glyph_ms']['p95'], 140)
        self.assertEqual(result['pooled']['fresh-reveal']['glyph_after_expose_ms']['p95'], 90)
        self.assertTrue(result['rollout_target_met'])
        for changed in [dict(started_ms=234), dict(effect='genie'), dict(separate_tiles=False), dict(reduce_motion=True)]:
            runs[9]['dock'].update(changed)
            self.assertFalse(trace.report(runs)['rollout_target_met'])
            runs[9]['dock'] = runs[10]['dock'].copy()
        runs[9]['samples'].pop()
        self.assertEqual(trace.report(runs)['warm_reveal']['fresh-reveal']['status'], 'blocked_control')

    def test_bare_trial_rejects_sleep_and_unobserved_exposure(self):
        row = dict(trial=0, failure=0, t0=2, td=3, tw=4, tk=5, dispatch=6, accepted=7, expose=4, visible=6, glyph=8,
                   layouts=None, clock=[1, 1, 1, 1, 1, 10, 10, 10])
        self.assertEqual(trace.sample(row, {}, 'bare-reveal')['failure'], 0)
        missing = trace.sample(dict(row, expose=None), {}, 'bare-reveal')
        self.assertNotEqual(missing['failure'], 0)
        self.assertIsNone(missing['visible_after_expose_ms'])
        row['clock'][-1] += 3000000
        self.assertNotEqual(trace.sample(row, {}, 'bare-reveal')['failure'], 0)

    def test_post_exposure_is_paired_per_attempt_and_does_not_hide_end_to_end_miss(self):
        runs = self.campaign()
        for run in runs[-3:]:
            run['samples'][0] = self.reveal_sample('fresh-reveal', 0, expose=500, content=3, glyph=5)
        result = trace.report(runs)
        metrics = result['pooled']['fresh-reveal']
        self.assertEqual([metrics[k]['p95'] for k in ('expose_ms', 'tk_ms', 'visible_ms', 'glyph_ms')], [500, 501, 503, 505])
        self.assertEqual([metrics[k]['p95'] for k in trace.POST_EXPOSE], [10, 90])
        self.assertEqual(result['warm_reveal']['fresh-reveal'], {'status': 'pass', 'end_to_end_miss': True})
        self.assertFalse(result['rollout_target_met'])
        for key in trace.POST_EXPOSE:
            for row in runs[-1]['samples']:
                row[key] = 200
            self.assertEqual(trace.report(runs)['warm_reveal']['fresh-reveal']['status'], 'fail')
            for row in runs[-1]['samples']:
                row[key] = 90

    def test_failing_incomplete_or_unclean_retained_baseline_vetoes_withheld_arms(self):
        runs = self.campaign()
        early = runs[:10] + runs[-3:] + runs[10:13]
        self.assertEqual(trace.report(early)['warm_reveal']['fresh-reveal']['status'], 'blocked_retained')
        runs += [dict(r, cell='park-reveal') for r in runs[-3:]]
        for mode in ('slow', 'failed', 'short', 'missing'):
            retained = runs[10]['samples']
            original = retained[:]
            if mode == 'slow':
                retained[:] = [self.reveal_sample('eager-reveal', i, glyph=200) for i in range(10)]
            elif mode == 'failed':
                retained[0] = dict(retained[0], failure=8)
            elif mode == 'short':
                retained.pop()
            else:
                retained[0] = dict(retained[0], expose_ms=None)
            result = trace.report(runs)
            for cell in ('fresh-reveal', 'park-reveal'):
                self.assertEqual(result['warm_reveal'][cell]['status'], 'blocked_retained', mode)
            self.assertFalse(result['rollout_target_met'])
            retained[:] = original

    def test_gate_requires_rotated_complete_launches_and_correct_input_in_every_switch(self):
        runs = self.campaign()
        self.assertEqual(trace.report(runs)['decision'], 'open_a2')
        self.assertFalse(trace.report(runs[:9])['rollout_target_met'])
        self.assertEqual(trace.report(runs[:3] * 3)['decision'], 'inconclusive')
        self.assertEqual(trace.report(runs[:8])['decision'], 'inconclusive')
        self.assertTrue(trace.report(runs)['rollout_target_met'])
        for sample in runs[-1]['samples']:
            sample['glyph_ms'] = 200
        self.assertFalse(trace.report(runs)['rollout_target_met'])
        runs[0]['samples'][0]['failure'] = 8
        self.assertEqual(trace.report(runs)['decision'], 'inconclusive')
        runs[0]['samples'].pop(0)
        self.assertEqual(trace.report(runs)['decision'], 'inconclusive')


if __name__ == '__main__':
    unittest.main()
