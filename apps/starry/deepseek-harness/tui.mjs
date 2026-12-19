#!/usr/bin/node
// This DSH release ships headless and web profiles. Keep session ownership in DSH.
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { stripVTControlCharacters } from 'node:util';

const terminal = createInterface({ input: process.stdin, output: process.stdout, prompt: 'dsh> ' });
let session;
let child;
terminal.on('SIGINT', () => {
    if (child) child.kill('SIGINT');
    else terminal.close();
});

async function turn(task) {
    const args = ['headless', '--json'];
    if (session) args.push('--session-id', session);
    // Stdin keeps user text (including leading dashes) out of the CLI options.
    child = spawn('dsh', [...args, '-'], { stdio: ['pipe', 'pipe', 'inherit'] });
    const closed = new Promise(resolve => child.once('close', (...args) => resolve(args)));
    child.on('error', err => console.error(err.message));
    child.stdin.on('error', err => console.error(err.message));
    child.stdin.end(task);
    let final;
    const events = createInterface({ input: child.stdout });
    try {
        for await (const line of events) {
            const event = JSON.parse(line);
            if (event.type === 'tool_call') console.log('Tool:', stripVTControlCharacters(event.tool));
            if (event.type === 'final') final = event;
        }
        const [code, signal] = await closed;
        if (code !== 0 || final?.reason?.kind !== 'completed' || !final.sessionId ||
            (session && session !== final.sessionId)) {
            throw new Error(`DSH turn failed (${signal ?? code})`);
        }
        session = final.sessionId;
        console.log('Assistant:', stripVTControlCharacters(final.text));
    } finally {
        if (child.exitCode === null && !child.signalCode) child.kill();
        await closed;
        child = undefined;
    }
}

try {
    const title = 'DeepSeek Harness  |  /new  /exit';
    console.log(process.stdout.isTTY ? '\x1b[1;36m' + title + '\x1b[0m' : title);
    terminal.prompt();
    for await (const line of terminal) {
        const task = line.trim();
        if (task === '/exit') break;
        if (task === '/new') session = undefined;
        else if (task) {
            console.log(session ? 'Resuming session...' : 'Starting session...');
            await turn(task);
        }
        if (!terminal.closed) terminal.prompt();
    }
} finally {
    terminal.close();
}
