// Only the model is scripted. DSH must perform all tool calls in the guest.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdir, mkdtemp, readFile, rm, statfs, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const interactive = process.argv[2] === '--tui';
// Starry mounts tmpfs on /tmp. Exercise the ext4 version guard on the root disk.
const base = interactive ? tmpdir() : '/var/tmp';
if (!interactive) {
    await mkdir(base, { recursive: true, mode: 0o1777 });
    assert.equal((await statfs(base)).type, 0xef53, 'task workspace must be on ext4');
}
const root = await mkdtemp(join(base, 'dsh-task-'));
const nonce = randomUUID();
const edited = `edited-${nonce}`;
const program = "console.log(require('node:fs').readFileSync('input.txt', 'utf8').toUpperCase())\n";
const calls = [
    ['read', { file_path: 'input.txt' }],
    ['edit', { file_path: 'input.txt', old_string: nonce, new_string: edited }],
    ['write', { file_path: 'run.cjs', content: program }],
    ['bash', { description: 'Run the generated program', command: 'node run.cjs > result.txt && cat result.txt' }],
];
let step = 0;

function reply(res, model, call, text) {
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    function send(type, fields = {}) {
        res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...fields })}\n\n`);
    }
    const usage = { input_tokens: 100, output_tokens: 10 };
    send('message_start', {
        message: { id: `msg_${step}`, type: 'message', role: 'assistant', model, content: [], usage },
    });
    const content_block = call
        ? { type: 'tool_use', id: `call_${step}`, name: call[0], input: {} }
        : { type: 'text', text: '' };
    send('content_block_start', { index: 0, content_block });
    const delta = call
        ? { type: 'input_json_delta', partial_json: JSON.stringify(call[1]) }
        : { type: 'text_delta', text };
    send('content_block_delta', { index: 0, delta });
    send('content_block_stop', { index: 0 });
    send('message_delta', { delta: { stop_reason: call ? 'tool_use' : 'end_turn' }, usage });
    send('message_stop');
    res.end();
}

const server = createServer(async (req, res) => {
    try {
        assert.equal(req.method, 'POST');
        assert.equal(req.url, '/v1/messages');
        let body = '';
        req.setEncoding('utf8');
        for await (const chunk of req) body += chunk;
        const { model, messages, tools } = JSON.parse(body);
        const last = messages.at(-1).content;
        assert.ok(tools?.length, 'expected DSH agent request with tools');
        if (interactive) {
            assert.ok(step < 2);
            assert.ok(JSON.stringify(last).includes(step ? 'recall' : 'remember'));
            if (step) {
                assert.ok(messages.some(m => m.role === 'assistant' && JSON.stringify(m.content).includes(nonce)));
            }
            reply(res, model, null, step ? 'context restored' : nonce);
            step++;
            return;
        }
        assert.ok(step <= calls.length);
        if (step > 0) {
            const result = last.find(block => block.type === 'tool_result');
            assert.ok(result, 'missing tool result');
            assert.equal(result.tool_use_id, `call_${step - 1}`);
            assert.ok(!result.is_error, JSON.stringify(result));
            if (step === 1) assert.ok(JSON.stringify(result).includes(nonce));
            if (step === calls.length) assert.ok(JSON.stringify(result).includes(edited.toUpperCase()));
        }
        const call = calls[step];
        if (call) assert.ok(tools.some(tool => tool.name === call[0]), tools.map(t => t.name).join(','));
        reply(res, model, call, 'task complete');
        console.log('DSH model response:', call?.[0] ?? 'final');
        step++;
    } catch (error) {
        console.error(error);
        res.writeHead(400).end('unexpected DSH request');
    }
});

try {
    await writeFile(join(root, 'input.txt'), nonce);
    const home = join(root, '.dsh');
    await mkdir(home);
    const patch = join(home, 'cordis.patch.yml');
    await writeFile(patch, '- id: session-title-llm\n  disabled: true\n');
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    // The isolated loopback fixture supplies a fixed command. No external model or user key.
    const child = spawn(interactive ? 'dsh-tui' : 'dsh', interactive ? [] : [
        'headless', '--json', '--permission-mode', 'danger-full-access',
        'Read input.txt, prefix its contents with "edited-", then write and run a Node program to uppercase the edited file into result.txt.',
    ], {
        cwd: root,
        env: {
            PATH: process.env.PATH, HOME: root, DSH_HOME: home, DSH_TELEMETRY_DISABLED: '1',
            DEEPSEEK_BASE_URL: `http://127.0.0.1:${server.address().port}`,
            DEEPSEEK_API_KEY: 'local-test',
        },
        stdio: interactive ? 'inherit' : ['ignore', 'pipe', 'inherit'],
        timeout: interactive ? 1_800_000 : 900_000,
        killSignal: 'SIGKILL',
    });
    let output = '';
    child.stdout?.setEncoding('utf8').on('data', chunk => { output += chunk; });
    const [code, signal] = await once(child, 'close');
    assert.equal(code, 0, signal ?? output.slice(-1200));
    if (interactive) {
        assert.equal(step, 2);
    } else {
        assert.equal(step, calls.length + 1);
        const final = JSON.parse(output.trim().split('\n').at(-1));
        assert.equal(final.type, 'final');
        assert.equal(final.text, 'task complete');
        assert.equal(await readFile(join(root, 'input.txt'), 'utf8'), edited);
        assert.equal(await readFile(join(root, 'run.cjs'), 'utf8'), program);
        assert.equal(await readFile(join(root, 'result.txt'), 'utf8'), edited.toUpperCase() + '\n');
    }
} finally {
    server.close();
    await rm(root, { recursive: true, force: true });
}
console.log(interactive ? 'DSH_TUI_PASSED' : 'DSH_TASK_PASSED');
