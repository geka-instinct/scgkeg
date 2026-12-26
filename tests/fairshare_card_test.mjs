// The Fair share card's sentence, tested against the function the page uses.
//
// The card is where two untrue statements lived: "each to 2 devices" after a
// pass that reached one, and a policy change explained as a device change. Both
// were strings nobody could fail a test on, so this harness loads the function
// out of ui.js - the same source the page ships - and checks what it says for
// the status reads the engine actually produces.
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

const dict = {
    'fair.inForce': ({ share, carrying, count, ceiling }) => `${share} each to ${carrying} of ${count} devices, ceiling ${ceiling}.`,
    'fair.stale': 'The number of online devices has changed since, so the slices no longer match.',
    'fair.stalePolicy': 'The policy changed since this share was applied.',
    'fair.aboveShare': ({ count }) => `${count} device(s) keep a limit above the share.`,
    'fair.divisionTarget': 'The ceiling is a division target, not a cap.',
    'fair.ceilingEnforced': 'The ceiling is enforced globally by the policy in force.',
};
const t = (key, vars) => {
    const entry = dict[key];
    if (typeof entry === 'function') return entry(vars || {});
    return entry === undefined ? `MISSING:${key}` : entry;
};

const cases = [];
const check = (name, text, expected, forbidden) => {
    const out = fairshareStatusLine(text, t);
    if (expected && !out.includes(expected)) {
        cases.push([false, `${name}: expected "${expected}", got "${out}"`]);
        return;
    }
    if (forbidden && out.includes(forbidden)) {
        cases.push([false, `${name}: should not contain "${forbidden}", got "${out}"`]);
        return;
    }
    cases.push([true, name]);
};

const partial = [
    'ceiling: 1024 kbit/s',
    'ceiling source: policy in force',
    'devices: 2',
    'carrying: 1 of 2',
    'share: 512 kbit/s',
].join('\n');
check('a partial pass says how many devices carry the share', partial, '512 kbit/s each to 1 of 2 devices', 'to 2 of 2');
check('a partial pass does not double the unit', partial, 'ceiling 1024 kbit/s.', 'kbit/s kbit/s');

const policyStale = [
    'ceiling: 1024 kbit/s',
    'ceiling source: policy in force',
    'devices: 2',
    'carrying: 2 of 2',
    'share: 512 kbit/s',
    'stale: the policy changed since this share was applied (1024 kbit/s applied, 4096 kbit/s now)',
].join('\n');
check('a policy change is explained as a policy change', policyStale, 'The policy changed', 'online devices has changed');

const deviceStale = [
    'ceiling: 1024 kbit/s',
    'ceiling source: policy in force',
    'devices: 3',
    'carrying: 3 of 3',
    'share: 341 kbit/s',
    'stale: applied 4000 s ago',
].join('\n');
check('a device-set change is explained as a device change', deviceStale, 'online devices has changed', 'The policy changed');

const aboveWithPolicy = [
    'ceiling: 1024 kbit/s',
    'ceiling source: policy in force',
    'devices: 2',
    'carrying: 0 of 2',
    'share: 512 kbit/s',
    'above: 1 device(s) keep a limit above the share, so the total can exceed the ceiling',
].join('\n');
check('a policy ceiling is called enforced', aboveWithPolicy, 'enforced globally by the policy in force', 'division target');

const aboveWithoutPolicy = [
    'ceiling: 1024 kbit/s',
    'ceiling source: last recorded, because no policy is in force',
    'devices: 2',
    'carrying: 0 of 2',
    'share: 512 kbit/s',
    'above: 1 device(s) keep a limit above the share, so the total can exceed the ceiling',
].join('\n');
check('a typed ceiling is called a division target', aboveWithoutPolicy, 'division target', 'enforced globally');

const noAbove = [
    'ceiling: 1024 kbit/s',
    'ceiling source: policy in force',
    'devices: 2',
    'carrying: 2 of 2',
    'share: 512 kbit/s',
].join('\n');
check('no above-share device means no cap sentence', noAbove, 'to 2 of 2 devices', 'device(s) keep a limit');

let failed = 0;
for (const [ok, message] of cases) {
    if (ok) console.log(`PASS: ${message}`);
    else { console.log(`FAIL: ${message}`); failed += 1; }
}
process.exit(failed === 0 ? 0 : 1);
