"""Portable checks of the actual injected script, not native/WebKit acceptance."""
import json
from pathlib import Path
import re
import shutil
import subprocess
import unittest


class WorkspaceRestartScriptTests(unittest.TestCase):
    def test_existing_lifecycle_receipts_cancel_and_document_identity(self):
        node = shutil.which('node')
        if not node:
            self.skipTest('Node is unavailable; native WebKit checks remain separate')
        source = (Path(__file__).resolve().parents[1] / 'Sources/WorkspaceKit/WorkspaceRestart.swift').read_text()
        script = re.search(r'WKUserScript\(source: """\n(.*?)\n\s*""", injectionTime:', source, re.S).group(1)
        script = script.replace(r'\(origin)', json.dumps('https://host.test')).replace(r'\(id)', 'a' * 32)
        harness = r'''
        import assert from 'node:assert/strict';
        import vm from 'node:vm';
        import {webcrypto} from 'node:crypto';
        const source = SCRIPT;
        function page(origin = 'https://host.test') {
          const events = new Map();
          const world = {location:{origin,pathname:'/'}, crypto:webcrypto,
            addEventListener:(name, callback)=>events.set(name, callback)};
          world.window = world; world.top = world;
          vm.runInNewContext(source, world);
          return {world, events};
        }
        const request = 'b'.repeat(32);
        const {world, events} = page();
        const adapter = world.__amplifierViewRestart;
        assert.equal(world.amplifierView.id, 'a'.repeat(32));
        assert.equal(Object.isFrozen(world.amplifierView), true);
        let calls = [], finish;
        world.amplifierViewLifecycle = {
          prepareRestart: id => {calls.push(['prepare', id]); return new Promise(resolve=>finish=resolve)},
          cancelRestart: id => calls.push(['cancel', id])
        };
        const original = adapter.document;
        assert.equal(await adapter.prepare('wrong-document', request), null);
        assert.equal(calls.length, 0);
        const pending = adapter.prepare(original, request);
        assert.equal(adapter.cancel(original, request), true);
        finish({version:1,viewId:'a'.repeat(32),requestId:request,ready:true});
        assert.equal(await pending, null, 'late readiness cannot undo cancellation');
        assert.deepEqual(calls, [['prepare',request],['cancel',request]]);
        world.amplifierViewLifecycle.prepareRestart = async id => ({version:1,viewId:'a'.repeat(32),requestId:id,ready:true});
        assert.equal((await adapter.prepare(original, request)).ready, true);
        events.get('pagehide')();
        assert.notEqual(adapter.document, original);
        assert.equal(await adapter.prepare(original, request), null);
        assert.deepEqual(calls.at(-1), ['cancel', request]);
        const fresh = page().world;
        fresh.amplifierViewLifecycle = {prepareRestart: async id => ({version:1,viewId:'foreign',requestId:id,ready:true})};
        assert.equal(await fresh.__amplifierViewRestart.prepare(fresh.__amplifierViewRestart.document,request), null);
        assert.equal(page('https://foreign.test').world.amplifierView, undefined);
        console.log('PASS: actual restart script identity, late cancellation, document retirement, and foreign origin');
        '''.replace('SCRIPT', json.dumps(script))
        result = subprocess.run([node, '--input-type=module'], input=harness, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('PASS:', result.stdout)


if __name__ == '__main__':
    unittest.main()
