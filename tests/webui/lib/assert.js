'use strict';

let pass = 0;
const failures = [];
let section = '';

function sect(name) {
  section = name;
  process.stdout.write(`\n== ${name}\n`);
}

function ok(msg) {
  pass++;
  process.stdout.write(`   ok   ${msg}\n`);
}

function fail(msg) {
  const prefix = section ? `[${section}] ` : '';
  failures.push(`${prefix}${msg}`);
  process.stdout.write(`   FAIL ${msg}\n`);
}

function eq(expected, actual, msg) {
  if (expected === actual) ok(msg);
  else fail(`${msg} -- expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
}

function truthy(cond, msg) {
  if (cond) ok(msg);
  else fail(msg);
}

function empty(list, msg) {
  eq('', [...new Set(list)].sort().join(','), msg);
}

function finish(banner) {
  process.stdout.write('\n----------------------------------------\n');
  if (failures.length === 0) {
    process.stdout.write(`PASS  ${pass} checks\n`);
    if (banner) process.stdout.write(`${banner}\n`);
    process.exit(0);
  }
  process.stdout.write(`FAIL  ${failures.length} of ${pass + failures.length} checks failed\n`);
  for (const f of failures) process.stdout.write(`   - ${f}\n`);
  process.exit(1);
}

module.exports = {
  sect,
  ok,
  fail,
  eq,
  truthy,
  assert: truthy,
  empty,
  finish,
};
