import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest
import zipfile
from contextlib import contextmanager
from types import SimpleNamespace
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location('signed_host_candidate', Path(__file__).with_name('signed-host-candidate.py'))
producer = importlib.util.module_from_spec(spec); spec.loader.exec_module(producer)


class SignedHostTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'archive').mkdir()
        self.archive = self.root / 'archive/amplifier-unified-1.2.3-darwin-aarch64.zip'
        self.archive.write_bytes(b'original canonical signed host zip')
        self.digest = producer.sha256(self.archive)
        (self.root / 'candidate.json').write_text(json.dumps({'version': '1.2.3', 'target': 'darwin-aarch64', 'sha256': self.digest}))

    def test_notary_submission_preserves_original_archive_and_records_exact_request(self):
        result = subprocess.CompletedProcess([], 0, b'{"id":"synthetic-request","status":"Accepted"}', b'')
        with patch.dict(os.environ, AMPLIFIER_NOTARY_PROFILE='test-profile'), patch.object(producer.subprocess, 'run', return_value=result) as run:
            producer.notarize(self.root)
        self.assertEqual(producer.sha256(self.archive), self.digest)
        recorded = json.loads((self.root / 'NOTARY-HOST.json').read_bytes())
        self.assertEqual(recorded['request_id'], 'synthetic-request')
        self.assertTrue(recorded['archiveUnchanged'])
        self.assertEqual(run.call_args.args[0][:4], ['xcrun', 'notarytool', 'submit', str(self.archive)])
        self.assertNotIn('staple', run.call_args.args[0])

    def test_uncertain_notary_result_is_retained_and_not_retried(self):
        result = subprocess.CompletedProcess([], 69, b'{"id":"synthetic-request","status":"In Progress"}', b'timed out')
        with patch.dict(os.environ, AMPLIFIER_NOTARY_PROFILE='test-profile'), patch.object(producer.subprocess, 'run', return_value=result) as run:
            with self.assertRaisesRegex(ValueError, 'saved submission'):
                producer.notarize(self.root)
        recorded = json.loads((self.root / 'NOTARY-HOST.json').read_bytes())
        self.assertEqual(recorded['status'], 'In Progress')
        self.assertEqual(recorded['exit_code'], 69)
        self.assertEqual(run.call_count, 1)

    def test_changed_archive_is_rejected_before_submission(self):
        self.archive.write_bytes(b'changed')
        with patch.object(producer.subprocess, 'run') as run:
            with self.assertRaisesRegex(ValueError, 'changed before'):
                producer.notarize(self.root)
        run.assert_not_called()


class SourceBindingTests(unittest.TestCase):
    APPLICATION = 'a' * 40
    PRODUCER = 'b' * 40
    SIGNER = 'c' * 40
    TARGET = 'darwin-aarch64'

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.tools, self.app = self.root / 'tools', self.root / 'application'
        self.heads = {str(self.tools): self.PRODUCER, str(self.app): self.APPLICATION}
        self.dirty = {}
        self.host = {'id': 34, 'run_attempt': 3, 'head_sha': self.PRODUCER,
                     'path': '.github/workflows/consumer-host-candidates.yml'}
        self.application = {'id': 12, 'run_attempt': 2, 'head_sha': self.APPLICATION}
        self.jobs = {'total_count': 2, 'jobs': [
            {'name': 'freeze', 'status': 'completed', 'conclusion': 'success'},
            {'name': 'native (darwin-aarch64, macos-15)', 'status': 'completed', 'conclusion': 'success'}]}
        self.artifacts = {'total_count': 0, 'artifacts': []}
        self.canonical = SimpleNamespace(validate_host_run=Mock(), validate_application_run=Mock(),
                                         validate_materialized_host_run=Mock())
        self.commands = []
        self.options = dict(producer_source=self.PRODUCER, original_attempt=3,
                            application_checkout=self.app, application_run='12', application_attempt=2)
        self.inputs = self.root / 'inputs'
        (self.inputs / 'frozen').mkdir(parents=True)
        self.saved_application = {
            'repository': 'microsoft/amplifier-unified', 'revision': self.APPLICATION,
            'run_id': '12', 'run_attempt': '2', 'workflow': '.github/workflows/release.yml',
            'status': 'completed', 'conclusion': 'success'}
        self.save_application()

    def save_application(self):
        (self.inputs / 'frozen/application-run.json').write_text(json.dumps(self.saved_application))

    def command(self, args, **kwargs):
        self.commands.append(args)
        if args[0] == 'git':
            return self.heads[args[2]] if args[3] == 'rev-parse' else self.dirty.get(args[2], '')
        paths = {'repos/microsoft/amplifier-unified/actions/runs/34': self.host,
                 'repos/microsoft/amplifier-unified/actions/runs/34/attempts/3/jobs?per_page=100': self.jobs,
                 'repos/microsoft/amplifier-unified/actions/runs/34/artifacts?per_page=100': self.artifacts,
                 'repos/microsoft/amplifier-unified/actions/runs/12': self.application}
        return json.dumps(paths[args[2]])

    @contextmanager
    def controlled(self):
        with patch.object(producer.subprocess, 'check_output', side_effect=self.command), \
                patch.object(producer, 'canonical_inputs', return_value=self.canonical):
            yield

    def validate(self):
        return producer.validate_original(self.tools, self.APPLICATION, '34', self.TARGET, **self.options)

    def test_separate_application_does_not_require_native_run_to_prepare_its_own_wheel(self):
        with self.controlled():
            self.validate()
        self.canonical.validate_host_run.assert_called_once_with(
            self.host, self.jobs['jobs'], source=self.PRODUCER, target=self.TARGET)
        self.canonical.validate_application_run.assert_called_once_with(
            self.application, source=self.APPLICATION, attempt=2)
        self.canonical.validate_materialized_host_run.assert_not_called()
        self.assertIn(['gh', 'api', 'repos/microsoft/amplifier-unified/actions/runs/34/attempts/3/jobs?per_page=100'], self.commands)

    def test_retained_runtime_binds_old_producer_and_attempt_separately_from_new_app_and_tools(self):
        old_source = 'd' * 40
        self.host.update(head_sha=old_source, status='completed', conclusion='cancelled',
                         run_started_at='2026-12-10T00:00:00Z', updated_at='2026-12-10T00:03:00Z')
        self.jobs['jobs'][1]['conclusion'] = 'cancelled'
        artifact = {'id': 7, 'name': 'consumer-host-' + self.TARGET, 'expired': False,
                    'created_at': '2026-12-10T00:02:00Z', 'digest': 'sha256:' + 'e' * 64,
                    'workflow_run': {'id': 34, 'head_sha': old_source}}
        self.artifacts.update(total_count=1, artifacts=[artifact])
        selected = {**producer.run_identity(old_source, '34', 3),
                    'artifactId': 7, 'artifact': artifact['name'], 'transportSha256': 'e' * 64,
                    'materialization': {'scope': 'materialized-runtime-only',
                                        'runConclusion': 'cancelled', 'targetConclusion': 'cancelled',
                                        'freezeJobId': 8, 'nativeJobId': 9, 'steps': [
                                            {'name': 'Run actual Work first chat under macOS loopback-only policy',
                                             'number': 12, 'status': 'completed', 'conclusion': 'cancelled'}]}}
        self.canonical.validate_materialized_host_run.return_value = selected
        original = json.dumps([self.host, self.jobs, self.artifacts], sort_keys=True)
        with self.controlled():
            result = producer.validate_original(self.tools, self.APPLICATION, '34', self.TARGET,
                **self.options, retained_runtime_source=old_source)
        self.assertIs(result, selected, 'Keep the canonical materialization evidence, including original outcomes')
        self.assertEqual(json.dumps([self.host, self.jobs, self.artifacts], sort_keys=True), original)
        self.canonical.validate_materialized_host_run.assert_called_once_with(
            self.host, self.jobs, self.artifacts, source=old_source, target=self.TARGET,
            run_id='34', attempt='3')
        self.canonical.validate_host_run.assert_not_called()
        self.canonical.validate_application_run.assert_called_once_with(
            self.application, source=self.APPLICATION, attempt=2)

    def test_retained_canonical_refusal_has_no_local_artifact_fallback(self):
        self.canonical.validate_materialized_host_run.side_effect = ValueError('original materialization refused')
        with self.controlled(), self.assertRaisesRegex(ValueError, 'original materialization refused'):
            producer.validate_original(self.tools, self.APPLICATION, '34', self.TARGET,
                **self.options, retained_runtime_source='d' * 40)
        self.canonical.validate_host_run.assert_not_called()

    def test_nonretained_cancelled_run_keeps_strict_host_validation(self):
        self.host.update(status='completed', conclusion='cancelled')
        self.canonical.validate_host_run.side_effect = ValueError('host build was not completed normally')
        with self.controlled(), self.assertRaisesRegex(ValueError, 'not completed normally'):
            self.validate()
        self.canonical.validate_host_run.assert_called_once_with(
            self.host, self.jobs['jobs'], source=self.PRODUCER, target=self.TARGET)
        self.canonical.validate_materialized_host_run.assert_not_called()
        self.canonical.validate_application_run.assert_not_called()

    def test_retained_workflow_skips_materialization_and_keeps_original_application_download(self):
        workflow = (Path(__file__).parents[1] / '.github/workflows/signed-host-candidate.yml').read_text()
        steps = workflow.split('\n      - ')[1:]
        distribution = next(row for row in steps if 'name: release-distributions' in row)
        self.assertNotIn('if:', distribution)
        frozen = next(row for row in steps if 'name: consumer-frozen-sources' in row)
        self.assertIn("if: inputs.retained_runtime_source == ''", frozen)
        materialize = next(row for row in steps if 'build_consumer_candidate.py' in row)
        self.assertIn("if: inputs.retained_runtime_source == ''", materialize)
        reuse = next(row for row in steps if ' reuse-runtime ' in row)
        self.assertIn("if: inputs.retained_runtime_source != ''", reuse)
        self.assertNotIn('build_consumer_candidate.py', reuse)
        self.assertNotIn('prepare_sandbox', reuse)

    def test_changed_or_dirty_checkouts_are_rejected_before_run_selection(self):
        for path in (self.tools, self.app):
            with self.subTest(path=path.name):
                old = self.heads[str(path)]
                self.heads[str(path)] = 'd' * 40
                with self.controlled(), self.assertRaisesRegex(ValueError, 'checkout must be clean'):
                    self.validate()
                self.heads[str(path)] = old
                self.dirty[str(path)] = ' M source.py'
                with self.controlled(), self.assertRaisesRegex(ValueError, 'checkout must be clean'):
                    self.validate()
                self.dirty.clear()
        self.assertFalse(any(command[0] == 'gh' for command in self.commands))

    def test_wrong_native_run_attempt_or_workflow_is_not_reused(self):
        for key, value in [('id', 35), ('run_attempt', 4), ('path', '.github/workflows/release.yml')]:
            with self.subTest(key=key), patch.dict(self.host, {key: value}), self.controlled():
                with self.assertRaisesRegex(ValueError, 'exact native producer'):
                    self.validate()
        self.canonical.validate_host_run.assert_not_called()

    def test_invalid_original_selection_is_rejected_before_git_or_github(self):
        for run_id, attempt in [('0', 1), ('34/attempts/1', 1), ('34', 0), ('34', True)]:
            with self.subTest(run_id=run_id, attempt=attempt), self.controlled():
                with self.assertRaisesRegex(ValueError, 'positive run ID and attempt'):
                    producer.validate_original(self.tools, self.PRODUCER, run_id, self.TARGET,
                                               original_attempt=attempt)
        self.assertEqual(self.commands, [])

    def test_partial_job_evidence_and_changed_application_identity_are_rejected(self):
        self.jobs['total_count'] = 3
        with self.controlled(), self.assertRaisesRegex(ValueError, 'full original job'):
            self.validate()
        self.jobs['total_count'] = 2
        self.application['id'] = 99
        with self.controlled(), self.assertRaisesRegex(ValueError, 'application run identity'):
            self.validate()
        self.canonical.validate_application_run.assert_not_called()

    def test_canonical_application_refusal_is_not_reinterpreted(self):
        self.canonical.validate_application_run.side_effect = ValueError('not a successful release preparation')
        with self.controlled(), self.assertRaisesRegex(ValueError, 'successful release preparation'):
            self.validate()

    def test_legacy_run_requires_its_own_successful_prepare_and_one_source(self):
        with self.controlled(), self.assertRaisesRegex(ValueError, 'original application run'):
            producer.validate_original(self.tools, self.APPLICATION, '34', self.TARGET,
                                       producer_source=self.PRODUCER)
        with self.controlled(), self.assertRaisesRegex(ValueError, 'own exact wheel'):
            producer.validate_original(self.tools, self.PRODUCER, '34', self.TARGET, original_attempt=3)
        self.jobs['jobs'].append({'name': 'prepare-candidate', 'status': 'completed', 'conclusion': 'success'})
        self.jobs['total_count'] = 3
        with self.controlled():
            producer.validate_original(self.tools, self.PRODUCER, '34', self.TARGET, original_attempt=3)
        self.canonical.validate_application_run.assert_not_called()

    def test_frozen_application_receipt_binds_the_run_attempt_and_source(self):
        args = dict(source=self.APPLICATION, application_run='12', application_attempt=2)
        producer.validate_frozen_application(self.inputs, **args)
        for key, value in [('revision', self.PRODUCER), ('run_id', '13'), ('run_attempt', '3'),
                           ('repository', 'example/another'), ('workflow', '.github/workflows/other.yml'),
                           ('status', 'in_progress'), ('conclusion', 'failure')]:
            with self.subTest(key=key), patch.dict(self.saved_application, {key: value}):
                self.save_application()
                with self.assertRaisesRegex(ValueError, 'different original application'):
                    producer.validate_frozen_application(self.inputs, **args)

    def prepare_receipt(self):
        distributions = self.inputs / 'distributions'; distributions.mkdir()
        self.wheel = distributions / 'amplifier_unified-1.2.3-py3-none-any.whl'
        with zipfile.ZipFile(self.wheel, 'x') as wheel:
            wheel.writestr('amplifier_web/cli.py', '# historical application fixture')
        output = self.root / 'native'; payload = output / 'host'
        payload.mkdir(parents=True); (output / 'archive').mkdir(); (output / 'first-chat').mkdir()
        bundle = {'product': 'amplifier-unified', 'version': '1.2.3', 'source': self.APPLICATION,
                  'target': self.TARGET, 'build_inputs': {'signing': {
                      'adHoc': False, 'kind': 'macos-codesign', 'files': ['python'],
                      'identity': 'Developer ID Application: Synthetic Fixture'}}}
        bundle_bytes = json.dumps(bundle).encode(); manifest_sha = hashlib.sha256(bundle_bytes).hexdigest()
        (payload / 'bundle.json').write_bytes(bundle_bytes)
        stem = 'amplifier-unified-1.2.3-' + self.TARGET
        archive = output / 'archive' / (stem + '.zip'); archive.write_bytes(b'sealed fixture')
        (output / 'archive' / (stem + '.manifest.json')).write_bytes(bundle_bytes)
        (output / 'candidate.json').write_text(json.dumps({'sha256': producer.sha256(archive),
            'manifestSha256': manifest_sha, 'revision': self.APPLICATION, 'target': self.TARGET}))
        (output / 'first-chat/first-chat-result.json').write_text(json.dumps({
            'ok': True, 'externalNetworkBlocked': True, 'workersExited': True, 'payloadUnchanged': True,
            'isolation': 'macos-seatbelt-loopback-only', 'source': self.APPLICATION}))
        (output / 'NOTARY-HOST.json').write_text(json.dumps({'status': 'Accepted',
            'archive_sha256': producer.sha256(archive), 'request_id': 'synthetic-request'}))
        prepared = {'source': self.APPLICATION, 'applicationSource': self.APPLICATION,
                    'producerSource': self.PRODUCER}
        (output / 'producer-inputs.json').write_text(json.dumps(prepared))
        return payload, output, prepared

    def make_receipt(self, payload, output):
        return producer.receipt(payload, output, self.inputs, source=self.APPLICATION, target=self.TARGET,
            checkout=self.tools,
            original_run='34', producer_source=self.SIGNER, producer_run='56', producer_attempt=4,
            unified_producer_source=self.PRODUCER, original_attempt=3,
            application_run='12', application_attempt=2)

    def test_receipt_keeps_legacy_signer_shape_and_distinguishes_all_three_sources(self):
        payload, output, _ = self.prepare_receipt()
        value = self.make_receipt(payload, output)
        self.assertEqual(value['producer'], {'repository': 'microsoft/amplifier-client-macos',
                         'revision': self.SIGNER, 'run_id': '56'})
        self.assertEqual(value['producer_run_attempt'], '4')
        self.assertEqual(value['source'], self.APPLICATION)
        self.assertEqual(value['original_inputs']['source'], self.APPLICATION)
        self.assertEqual(value['original_inputs']['run_id'], '34')
        self.assertEqual(value['application'], producer.run_identity(self.APPLICATION, '12', 2))
        self.assertEqual(value['host_producer'], producer.run_identity(self.PRODUCER, '34', 3))
        self.assertIn('frozen/application-run.json', value['original_inputs']['files'])

    def test_receipt_refuses_a_build_from_different_producer_or_application_bytes(self):
        payload, output, prepared = self.prepare_receipt()
        for key in ('source', 'applicationSource', 'producerSource'):
            with self.subTest(key=key), patch.dict(prepared, {key: 'd' * 40}):
                (output / 'producer-inputs.json').write_text(json.dumps(prepared))
                with self.assertRaisesRegex(ValueError, 'source binding'):
                    self.make_receipt(payload, output)

    def test_legacy_receipt_without_separate_build_fields_remains_usable(self):
        payload, output, _ = self.prepare_receipt()
        (output / 'producer-inputs.json').unlink()
        value = producer.receipt(payload, output, self.inputs, source=self.APPLICATION, target=self.TARGET,
            checkout=self.tools,
            original_run='34', original_attempt=3, producer_source=self.SIGNER, producer_run='56')
        self.assertEqual(value['application'], value['host_producer'])
        self.assertEqual(value['application']['run_attempt'], '3')
        self.assertNotIn('composition', value)

    def composed_receipt(self):
        payload, output, _ = self.prepare_receipt()
        with zipfile.ZipFile(self.wheel, 'a') as wheel:
            wheel.writestr('amplifier_web/consumer_composition.py', '# common delivery fixture')
        common = self.inputs / 'distributions/amplifier-application-1.2.3.zip'
        common.write_bytes(b'original common application archive')
        split = output / 'composition'; split.mkdir()
        runtime = split / f'amplifier-runtime-1.2.3-{self.TARGET}.zip'
        runtime.write_bytes(b'final signed runtime archive')
        candidate = json.loads((output / 'candidate.json').read_bytes())
        facts = lambda path: {'name': path.name, 'sha256': producer.sha256(path), 'size': path.stat().st_size}
        selected = {'application': facts(common), 'runtime': {**facts(runtime), 'inputSha256': 'e' * 64},
                    'completeManifestSha256': candidate['manifestSha256']}
        candidate['composition'] = selected
        (output / 'candidate.json').write_text(json.dumps(candidate))
        (split / 'inputs.json').write_text(json.dumps(selected))
        shared = SimpleNamespace(verify_application=Mock(), verify_runtime=Mock(return_value={
            'composition': {'inputSha256': 'e' * 64}}),
            bundles=SimpleNamespace(_regular=lambda path: path.lstat(), _object=dict))
        return payload, output, common, runtime, selected, shared

    def test_signed_composition_binds_original_application_and_final_notarized_runtime(self):
        payload, output, common, runtime, selected, shared = self.composed_receipt()
        before = {path: path.read_bytes() for path in self.root.rglob('*') if path.is_file()}
        with patch.object(producer, 'canonical_composition', return_value=shared) as load:
            result = self.make_receipt(payload, output)
        load.assert_called_once_with(self.tools)
        shared.verify_application.assert_called_once_with(self.wheel, common, version='1.2.3', revision=self.APPLICATION)
        shared.verify_runtime.assert_called_once_with(payload, common, runtime,
            expected_manifest_sha256=selected['completeManifestSha256'], target=self.TARGET)
        self.assertEqual(result['composition'], selected)
        self.assertEqual(result['application'], producer.run_identity(self.APPLICATION, '12', 2))
        self.assertEqual(result['manifest']['sha256'], selected['completeManifestSha256'])
        self.assertEqual(result['signing']['notary_request_id'], 'synthetic-request')
        self.assertTrue(result['signing']['archiveUnchanged'])
        self.assertFalse(result['qualification']['publicRelease'])
        self.assertEqual(before, {path: path.read_bytes() for path in self.root.rglob('*') if path.is_file()})

    def test_current_application_cannot_silently_use_historical_receipt_without_split(self):
        payload, output, common, _, _, shared = self.composed_receipt()
        common.unlink()
        shared.verify_application.side_effect = ValueError('missing original common application')
        with patch.object(producer, 'canonical_composition', return_value=shared):
            with self.assertRaisesRegex(ValueError, 'missing original common application'):
                self.make_receipt(payload, output)
        shared.verify_runtime.assert_not_called()

    def test_stale_signed_runtime_refuses_without_rebuilding_or_writing_receipt(self):
        payload, output, _, _, _, shared = self.composed_receipt()
        shared.verify_runtime.side_effect = ValueError('runtime differs from final signed host')
        with patch.object(producer, 'canonical_composition', return_value=shared):
            with self.assertRaisesRegex(ValueError, 'final signed host'):
                self.make_receipt(payload, output)
        self.assertFalse((output / 'SIGNED-HOST-INFO.json').exists())

    def test_changed_candidate_or_saved_composition_facts_refuse(self):
        payload, output, _, _, selected, shared = self.composed_receipt()
        files = [output / 'candidate.json', output / 'composition/inputs.json']
        for path in files:
            original = path.read_bytes()
            for row, field, changed in [('application', 'sha256', 'f' * 64),
                                        ('runtime', 'size', 1), ('runtime', 'inputSha256', 'f' * 64),
                                        (None, 'completeManifestSha256', 'f' * 64)]:
                with self.subTest(file=path.name, row=row, field=field):
                    value = json.loads(original)
                    facts = value['composition'] if path == files[0] else value
                    (facts[row] if row else facts)[field] = changed
                    path.write_text(json.dumps(value))
                    with patch.object(producer, 'canonical_composition', return_value=shared):
                        with self.assertRaisesRegex(ValueError, 'original producer binding'):
                            self.make_receipt(payload, output)
                    path.write_bytes(original)

    def test_original_wheel_is_required_even_for_historical_application(self):
        payload, output, _ = self.prepare_receipt()
        self.wheel.unlink()
        with self.assertRaisesRegex(ValueError, 'one exact original application wheel'):
            self.make_receipt(payload, output)

    def test_historical_application_refuses_unbound_composition_claim(self):
        payload, output, _ = self.prepare_receipt()
        (output / 'composition').mkdir()
        with self.assertRaisesRegex(ValueError, 'Historical application'):
            self.make_receipt(payload, output)

    def test_workflow_downloads_application_and_native_inputs_from_distinct_owners(self):
        workflow = (Path(__file__).parents[1] / '.github/workflows/signed-host-candidate.yml').read_text()
        downloads = workflow.split('      - uses: actions/download-artifact@')[1:]
        self.assertEqual(len(downloads), 4)
        for block, name in zip(downloads, ['release-distributions', 'host-source-resolution', 'consumer-frozen-sources']):
            self.assertIn('          name: ' + name + '\n', block)
            expected = 'inputs.original_run' if name == 'consumer-frozen-sources' else 'inputs.application_run || inputs.original_run'
            self.assertIn('          run-id: ${{ ' + expected + ' }}\n', block)
        self.assertLess(workflow.index(' validate-inputs '), workflow.index('Prepare existing Developer ID'))
        self.assertIn('application_args=(--application-checkout "$GITHUB_WORKSPACE/application-unified")', workflow)
        self.assertIn('ref: ${{ inputs.producer_source || inputs.source }}', workflow)
        for path in ('candidate.json', 'composition', 'inputs/materialization.json', 'inputs/wheel-receipts.json',
                     'inputs/uv.lock', 'runtime-configuration.json', 'first-chat/configuration-closure-result.json'):
            self.assertIn('${{ runner.temp }}/signed-host/' + path, workflow)
        self.assertLess(workflow.index(' notarize '), workflow.index(' receipt '))

    def test_workflow_forwards_original_runtime_configuration_when_present(self):
        workflow = (Path(__file__).parents[1] / '.github/workflows/signed-host-candidate.yml').read_text()
        step = workflow.split('      - name: Build native payload with Developer ID before canonical inventory and seal\n', 1)[1]
        script = textwrap.dedent(step.split('      - name:', 1)[0].split('        run: |\n', 1)[1])
        workspace = self.root / 'workspace with spaces'
        frozen = workspace / 'original-inputs/frozen'; frozen.mkdir(parents=True)
        configuration = frozen / 'runtime-configuration.json'
        capture = self.root / 'arguments'
        stub = 'uv() { :; }\npython() { printf "%s\\0" "$@" > "$CAPTURE"; }\n'
        for configured in (False, True):
            with self.subTest(configured=configured):
                if configured:
                    configuration.write_text('{"profiles":["work","anchors"]}\n')
                subprocess.run(['bash', '-e', '-o', 'pipefail', '-c', stub + script],
                    cwd=workspace, check=True, capture_output=True, text=True,
                    env={'GITHUB_WORKSPACE': str(workspace), 'RUNNER_TEMP': str(self.root / 'runner temp'),
                         'APPLICATION_RUN': '12', 'APPLICATION_SOURCE': self.APPLICATION,
                         'AMPLIFIER_SIGNING_IDENTITY': 'Developer ID Application: Synthetic Fixture',
                         'CAPTURE': str(capture)})
                args = capture.read_bytes().decode().rstrip('\0').split('\0')
                self.assertEqual(args[:2], ['-B', 'canonical-unified/scripts/build_consumer_candidate.py'])
                self.assertEqual(args[args.index('--source') + 1], self.APPLICATION)
                self.assertEqual(args[args.index('--application-checkout') + 1], str(workspace / 'application-unified'))
                self.assertEqual(args[args.index('--runtime-lock') + 1], str(frozen / 'runtime-seed.lock'))
                self.assertEqual(args.count('--configuration'), int(configured))
                if configured:
                    self.assertEqual(args[args.index('--configuration') + 1], str(configuration))
                    self.assertEqual(configuration.read_text(), '{"profiles":["work","anchors"]}\n')

    def test_workflow_qualifies_signed_configuration_with_original_digest_under_network_denial(self):
        workflow = (Path(__file__).parents[1] / '.github/workflows/signed-host-candidate.yml').read_text()
        step = workflow.split('      - name: Qualify actual signed Work worker with external networking denied\n', 1)[1]
        script = textwrap.dedent(step.split('      - name:', 1)[0].split('        run: |\n', 1)[1])
        self.assertEqual(script.count('/usr/bin/sandbox-exec '), 1)
        script = script.replace('/usr/bin/sandbox-exec ', 'capture_qualification ', 1)
        workspace = self.root / 'workspace with spaces'; workspace.mkdir()
        runner = self.root / 'runner temp'
        output = runner / 'signed-host'
        payload = output / 'host'; payload.mkdir(parents=True)
        bundle = payload / 'bundle.json'; bundle.write_text('{"python":"python/bin/python3"}\n')
        archive = output / 'archive' / f'amplifier-unified-1.2.3-{self.TARGET}.zip'
        archive.parent.mkdir(); archive.write_bytes(b'original signed archive')
        archive_digest = producer.sha256(archive)
        (output / 'candidate.json').write_text(json.dumps({
            'version': '1.2.3', 'target': self.TARGET, 'sha256': archive_digest}))
        configuration = output / 'runtime-configuration.json'
        declared = b'{"profiles":["work","anchors"]}\n'
        original_digest = hashlib.sha256(declared).hexdigest()
        capture = self.root / 'qualification-arguments'
        stub = 'python() { "$TEST_PYTHON" "$@"; }\ncapture_qualification() { printf "%s\\0" "$@" > "$CAPTURE"; }\n'
        for file_present, digest_present in ((False, False), (True, True), (True, False), (False, True)):
            with self.subTest(file_present=file_present, digest_present=digest_present):
                configuration.unlink(missing_ok=True)
                if file_present:
                    configuration.write_bytes(declared)
                digest = original_digest if digest_present else None
                (output / 'producer-inputs.json').write_text(json.dumps({'configurationSha256': digest}))
                subprocess.run(['bash', '-e', '-o', 'pipefail', '-c', stub + script],
                    cwd=workspace, check=True, capture_output=True, text=True,
                    env={'GITHUB_WORKSPACE': str(workspace), 'RUNNER_TEMP': str(runner),
                         'TEST_PYTHON': sys.executable, 'CAPTURE': str(capture)})
                args = capture.read_bytes().decode().split('\0')[:-1]
                self.assertEqual(args[:6], ['-f', str(workspace / 'canonical-unified/tests/fixtures/consumer_loopback_macos.sb'),
                    str(payload / 'python/bin/python3'), '-B', '-I',
                    str(workspace / 'canonical-unified/tests/fixtures/consumer_first_chat.py')])
                self.assertEqual(args[args.index('--payload') + 1], str(payload))
                self.assertEqual(args[args.index('--manifest-sha256') + 1], hashlib.sha256(bundle.read_bytes()).hexdigest())
                self.assertEqual(args[args.index('--archive') + 1], str(archive))
                self.assertEqual(args[args.index('--archive-sha256') + 1], archive_digest)
                self.assertEqual(args[args.index('--output') + 1], str(output / 'first-chat'))
                self.assertNotIn('--qualified-home', args)
                self.assertEqual(producer.sha256(archive), archive_digest)
                configured = file_present or digest_present
                self.assertEqual(args.count('--configuration'), int(configured))
                self.assertEqual(args.count('--configuration-sha256'), int(configured))
                if configured:
                    self.assertEqual(args[args.index('--configuration') + 1], str(configuration))
                    self.assertEqual(args[args.index('--configuration-sha256') + 1], digest or '')


class RetainedRuntimeTests(unittest.TestCase):
    """Producer orchestration; native signing and probe remain separate owners."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.inputs, self.output = self.root / 'inputs', self.root / 'output'
        self.retained = self.inputs / 'retained'
        self.target, self.old_source, self.source = 'darwin-aarch64', 'a' * 40, 'b' * 40
        self.tools_source = 'c' * 40
        def write(path, value):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(value))
        self.write = write
        self.manifest = {'source': self.old_source, 'version': '1.2.3', 'target': self.target,
                         'python': 'python/bin/python3.13', 'build_inputs': {}, 'files': [],
                         'composition': {'runtimeInputSha256': 'd' * 64}}
        original = self.retained / 'archive' / f'amplifier-unified-1.2.3-{self.target}.manifest.json'
        write(original, self.manifest)
        self.runtime = self.retained / 'composition' / f'amplifier-runtime-1.2.3-{self.target}.zip'
        self.runtime.parent.mkdir(); self.runtime.write_bytes(b'exact original runtime')
        selected = {'name': self.runtime.name, 'sha256': producer.sha256(self.runtime),
                    'size': self.runtime.stat().st_size, 'inputSha256': 'd' * 64}
        self.runtime_sha256 = selected['sha256']
        self.candidate = {'source': self.old_source, 'version': '1.2.3', 'target': self.target,
                          'manifestSha256': producer.sha256(original), 'qualification': {'original': True},
                          'composition': {'runtime': selected}}
        write(self.retained / 'candidate.json', self.candidate)
        write(self.retained / 'composition/inputs.json', self.candidate['composition'])
        write(self.retained / 'producer-inputs.json', {'source': self.old_source, 'producerSource': 'e' * 40})
        write(self.inputs / 'runtime-original.json', {'revision': 'e' * 40, 'artifactId': 7})
        for name in ('materialization.json', 'wheel-receipts.json', 'uv.lock'):
            path = self.retained / 'inputs' / name; path.parent.mkdir(exist_ok=True)
            path.write_bytes(b'unchanged original ' + name.encode())
        distributions = self.inputs / 'distributions'; distributions.mkdir()
        (distributions / 'amplifier_unified-1.2.4-py3-none-any.whl').write_bytes(b'new original wheel')
        (distributions / 'amplifier-application-1.2.4.zip').write_bytes(b'new original app')
        self.qualification = SimpleNamespace(load=lambda p, **kw: json.loads(Path(p).read_bytes()),
            verify=Mock(), reused_graph=Mock(), qualify=Mock(return_value={'currentProbe': True}))
        self.signer = SimpleNamespace(sign_runtime=Mock(return_value={'kind': 'macos-codesign', 'adHoc': False}))
        self.packaging = SimpleNamespace(read_wheel=Mock(return_value=SimpleNamespace(version='1.2.4')),
                                         inventory=Mock(return_value=[]))
        def manifest(app, runtime, path, **kw):
            self.assertEqual(kw['expected_runtime_inputs'], 'd' * 64)
            self.write(path, {**self.manifest, 'source': self.source, 'version': '1.2.4'})
            return json.loads(path.read_bytes())
        def compose(app, runtime, path, host, **kw):
            self.assertEqual(kw['recipe']['runtime']['sha256'], producer.sha256(self.runtime))
            host.mkdir(); (host / 'bundle.json').write_bytes(path.read_bytes())
        def split(host, app, path, **kw):
            path.write_bytes(b'signed runtime')
            return {'composition': {'inputSha256': 'f' * 64}}
        def seal(host, folder, **kw):
            folder.mkdir()
            return {'manifestSha256': kw['expected_sha256'], 'source': self.source, 'version': '1.2.4'}
        self.shared = SimpleNamespace(_identity=Mock(), bundles=SimpleNamespace(_regular=lambda p: p.lstat(), MAX_MANIFEST_BYTES=1024**2),
            _read_runtime_manifest=Mock(return_value=(b'original runtime descriptor', {'composition': {'inputSha256': 'd' * 64}})),
            verify_application=Mock(return_value={'exactApplication': True}), write_manifest=manifest,
            compose=compose, package_runtime=split, _json=lambda v: json.dumps(v).encode())
        self.sealing = SimpleNamespace(seal=seal)

    def produce(self):
        return producer.reuse_runtime(self.root, self.inputs, self.output, source=self.source,
            producer_source=self.tools_source, target=self.target, runtime_sha256=self.runtime_sha256,
            identity='Developer ID Application: Test')

    def test_reuses_originals_and_checks_new_signed_graph_without_materialization(self):
        original = {p: p.read_bytes() for p in self.inputs.rglob('*') if p.is_file()}
        with patch.object(producer, 'canonical_composition', return_value=self.shared), \
             patch.object(producer, 'canonical_tools', return_value=(self.signer, self.qualification, self.sealing, self.packaging)):
            result = self.produce()
        self.assertEqual(original, {p: p.read_bytes() for p in self.inputs.rglob('*') if p.is_file()})
        self.signer.sign_runtime.assert_called_once()
        self.assertEqual(self.qualification.verify.call_args.args[0], {'original': True})
        self.qualification.reused_graph.assert_called_once()
        reuse = self.qualification.qualify.call_args.kwargs['runtime_reuse']
        self.assertEqual(reuse['archive']['sha256'], producer.sha256(self.runtime))
        self.assertEqual(result['composition']['runtime']['inputSha256'], 'f' * 64)
        self.assertFalse(result['published'])
        self.assertEqual((self.output / 'inputs/materialization.json').read_bytes(),
                         (self.retained / 'inputs/materialization.json').read_bytes())

    def test_wrong_original_runtime_stops_before_signing(self):
        self.candidate['composition']['runtime']['sha256'] = '0' * 64
        self.write(self.retained / 'candidate.json', self.candidate)
        with patch.object(producer, 'canonical_composition', return_value=self.shared), \
             patch.object(producer, 'canonical_tools', return_value=(self.signer, self.qualification, self.sealing, self.packaging)):
            with self.assertRaisesRegex(ValueError, 'original composition'):
                self.produce()
        self.signer.sign_runtime.assert_not_called()
        self.assertFalse(self.output.exists())

    def test_same_size_changed_runtime_archive_stops_before_signing(self):
        original = self.runtime.read_bytes()
        self.runtime.write_bytes(bytes([original[0] ^ 1]) + original[1:])
        self.assertEqual(self.runtime.stat().st_size, len(original))
        with patch.object(producer, 'canonical_composition', return_value=self.shared), \
             patch.object(producer, 'canonical_tools', return_value=(self.signer, self.qualification, self.sealing, self.packaging)):
            with self.assertRaisesRegex(ValueError, 'original composition'):
                self.produce()
        self.signer.sign_runtime.assert_not_called()
        self.assertFalse(self.output.exists())


if __name__ == '__main__':
    unittest.main()
