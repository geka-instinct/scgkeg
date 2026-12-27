// The Fair share card's sentence, tested against the function the page uses.
//
// The card is where two untrue statements lived: "each to 2 devices" after a
// pass that reached one, and a policy ceiling called a division target. Both
// were strings nobody could fail a test on, so this harness loads the function
// out of ui.js - the same source the page ships - and compares the whole line
// it produces with the whole line it should produce, against the real status
// text the script prints. A loose substring check is what let a sentence
// arrive twice and still pass.
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const here = dirname(fileURLToPath(import.meta.url));
const ui = readFileSync(join(here, '..', 'webroot', 'js', 'ui.js'), 'utf8');
const start = ui.indexOf('export function fairshareStatusLine');
if (start < 0) {
    console.error('fairshareStatusLine is missing from ui.js');
    process.exit(1);
}
let depth = 0;
let end = -1;
for (let i = ui.indexOf('{', start); i < ui.length; i += 1) {
    if (ui[i] === '{') depth += 1;
    else if (ui[i] === '}') {
        depth -= 1;
        if (depth === 0) { end = i + 1; break; }
    }
}
const source = ui.slice(start, end).replace('export ', '');
const fairshareStatusLine = new Function(`${source}; return fairshareStatusLine;`)();

// The English strings, read from the file the page ships rather than retyped,
// so a change to a sentence is a change to what this test expects.
const langText = readFileSync(join(here, '..', 'webroot', 'js', 'lang', 'en.js'), 'utf8');
const dict = {};
for (const m of langText.matchAll(/"([\w.]+)":\s*"((?:[^"\\]|\\.)*)"/g)) {
    dict[m[1]] = m[2].replace(/\\"/g, '"').replace(/\\n/g, '\n');
}
const t = (key, vars) => {
    const entry = dict[key];
    if (entry === undefined) return `MISSING:${key}`;
    return entry.replace(/\{(\w+)\}/g, (_, name) => (vars && vars[name] !== undefined ? String(vars[name]) : `{${name}}`));
};

const cases = [];
const check = (name, text, expected) => {
    const out = fairshareStatusLine(text, t);
    if (out === expected) cases.push([true, name]);
    else cases.push([false, `${name}\n  expected: ${expected}\n  got:      ${out}`]);
};

const BINDS = dict['fair.ceilingBinds'];
const ABOVE = dict['fair.aboveShare'];

// The status text the script prints, field for field, for a partial pass with a
// device held above the share under a policy in force.
const policyStatus = [
    'ceiling: 1024 kbit/s',
    'ceiling source: policy in force',
    'ceiling applies: traffic without its own device limit',
    'devices: 2',
    'carrying: 1 of 2',
    'above: 1 device(s) keep a limit above the share, so the total can exceed the ceiling',
    'note: a device with its own limit can exceed the ceiling',
    'share: 512 kbit/s',
].join('\n');

check(
    'the card says what the ceiling applies to, and the above-share sentence appears once',
    policyStatus,
    `512 kbit/s each to 1 of 2 devices, ceiling 1024 kbit/s. ${ABOVE.replace('{count}', '1')} ${BINDS}`,
);

// The same status with no policy in force: the ceiling is only divided.
const typedStatus = [
    'ceiling: 1024 kbit/s',
    'ceiling source: last recorded, because no policy is in force',
    'ceiling applies: nothing; no policy is in force, so this ceiling is a division target and is not applied to any device',
    'devices: 2',
    'carrying: 1 of 2',
    'above: 1 device(s) keep a limit above the share, so the total can exceed the ceiling',
    'note: a device with its own limit can exceed the share; the ceiling is only a division target here',
    'share: 512 kbit/s',
].join('\n');

check(
    'with no policy the card says the ceiling is only a division target',
    typedStatus,
    `512 kbit/s each to 1 of 2 devices, ceiling 1024 kbit/s. ${ABOVE.replace('{count}', '1')} ${dict['fair.divisionTarget']}`,
);

// Case B of the table: the policy carries a different rate from the one the
// state recorded. The status names the applied rate and the recorded one
// separately, and the card has to show the applied rate and the applied
// sentence - not the division-target sentence, which is false here.
const policyDiffers = [
    'ceiling: 12000 kbit/s',
    'ceiling source: policy in force',
    'ceiling applied: 6000 kbit/s, from the policy in force',
    'ceiling recorded: 12000 kbit/s, from an earlier pass, not applied',
    'devices: 2',
    'carrying: 1 of 2',
    'above: 1 device(s) keep a limit above the share, so the total can exceed the ceiling',
    'note: a device with its own limit can exceed the ceiling',
    'share: 3000 kbit/s',
].join('\n');
check(
    'a policy rate that differs from the recorded ceiling is the rate the card shows, with the applied sentence',
    policyDiffers,
    `3000 kbit/s each to 1 of 2 devices, ceiling 6000 kbit/s. ${ABOVE.replace('{count}', '1')} ${BINDS}`,
);

// A device-set change is a device change, and a policy change is a policy
// change: the two stale reasons are different sentences.
const deviceStale = [
    'ceiling: 1024 kbit/s',
    'ceiling source: policy in force',
    'ceiling applies: traffic without its own device limit',
    'devices: 3',
    'carrying: 3 of 3',
    'stale: applied 4000 s ago',
    'share: 341 kbit/s',
].join('\n');
check(
    'a device-set change is explained as a device change',
    deviceStale,
    `341 kbit/s each to 3 of 3 devices, ceiling 1024 kbit/s. ${dict['fair.stale']}`,
);

const policyStale = [
    'ceiling: 1024 kbit/s',
    'ceiling source: policy in force',
    'ceiling applies: traffic without its own device limit',
    'devices: 2',
    'carrying: 2 of 2',
    'stale: the policy changed since this share was applied (1024 kbit/s applied, 4096 kbit/s now)',
    'share: 512 kbit/s',
].join('\n');
check(
    'a policy change is explained as a policy change',
    policyStale,
    `512 kbit/s each to 2 of 2 devices, ceiling 1024 kbit/s. ${dict['fair.stalePolicy']}`,
);

// The carrying count comes from "carrying:", not from "devices:".
const partial = [
    'ceiling: 1024 kbit/s',
    'ceiling source: policy in force',
    'ceiling applies: traffic without its own device limit',
    'devices: 4',
    'carrying: 1 of 4',
    'share: 256 kbit/s',
].join('\n');
check(
    'the carrying count comes from carrying:, not devices:',
    partial,
    '256 kbit/s each to 1 of 4 devices, ceiling 1024 kbit/s.',
);

// No device above the share means no cap sentence at all.
const noAbove = [
    'ceiling: 1024 kbit/s',
    'ceiling source: policy in force',
    'ceiling applies: traffic without its own device limit',
    'devices: 2',
    'carrying: 2 of 2',
    'share: 512 kbit/s',
].join('\n');
check('no above-share device means no cap sentence', noAbove, '512 kbit/s each to 2 of 2 devices, ceiling 1024 kbit/s.');

// The unit is not doubled, whatever the fields say.
const out = fairshareStatusLine(policyStatus, t);
if (/kbit\/s\s+kbit\/s/.test(out)) cases.push([false, 'the card doubles the unit']);
else cases.push([true, 'the card does not double the unit']);

let failed = 0;
for (const [ok, message] of cases) {
    if (ok) console.log(`PASS: ${message}`);
    else { console.log(`FAIL: ${message}`); failed += 1; }
}
process.exit(failed === 0 ? 0 : 1);
