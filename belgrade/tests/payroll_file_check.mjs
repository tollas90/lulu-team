// A person moved between two restaurants of one company within a month is paid each bonus, allowance and repayment once,
// and a leaver's unpaid advance or loan is worked out. Run: node belgrade/tests/payroll_file_check.mjs
import { readFileSync } from 'node:fs';
import assert from 'node:assert';
const app = readFileSync(new URL('../web/app.js', import.meta.url), 'utf8');
const take = (name) => { const a = app.indexOf(`function ${name}(`); assert(a >= 0, name); return app.slice(a, app.indexOf('\n}', a) + 2); };
const parseYmd = (s) => new Date(`${s}T00:00:00`);
const { itemOnRow, owedAfter } = new Function('parseYmd', `${take('pausedTo')}\n${take('itemOnRow')}\n${take('owedAfter')}\nreturn { itemOnRow, owedAfter };`)(parseYmd);
const homes = { restaurants: ['a', 'b'], home: 'b' };
const items = [{ restaurant_id: 'a', amount: 20000 }, { restaurant_id: 'b', amount: 6000 }, { restaurant_id: 'elsewhere', amount: 10000 }];
const paid = (rid) => items.filter((i) => itemOnRow(i, homes, rid)).reduce((t, i) => t + i.amount, 0);
assert.equal(paid('a'), 20000);
assert.equal(paid('b'), 16000);
assert.equal(paid('a') + paid('b'), 36000, 'each item once');
assert(itemOnRow(items[0], { restaurants: ['b'], home: 'b' }, 'b'), 'one row: everything is on it');
assert.equal(owedAfter({ kind: 'loan', amount: 30000, monthly_installment: 10000, effective_date: '2026-11-01' }, '2026-12-01'), 10000);
assert.equal(owedAfter({ kind: 'advance', amount: 5000, effective_date: '2026-12-01' }, '2026-12-01'), 0);
assert.equal(owedAfter({ kind: 'bonus', amount: 5000, monthly_installment: 100, effective_date: '2026-12-01' }, '2026-12-01'), 0);
assert.equal(owedAfter({ kind: 'loan', amount: 30000, monthly_installment: 10000, effective_date: '2026-11-01', pauses: ['2026-12-01'] }, '2026-12-01'), 20000, 'no instalment in a month without pay');
console.log('payroll file: moved people are paid once; leaver balances worked out.');

// "Download this table": only a real number becomes a number; a Serbian date stays as it is shown (board r24).
const shownNumber = new Function(`${take('shownNumber')}\nreturn shownNumber;`)();
assert.equal(shownNumber('30.12.2026.', true), '30.12.2026.');
assert.equal(shownNumber('30.12.', true), '30.12.');
assert.equal(shownNumber('21.12', true), '21.12');
assert.equal(shownNumber('1.234,5', true), 1234.5);
assert.equal(shownNumber('2.039', true), 2039);
assert.equal(shownNumber('−12,5 %', true), -12.5);
assert.equal(shownNumber('1,234.5', false), 1234.5);
assert.equal(shownNumber('30/12/2026', false), '30/12/2026');
console.log('table download: dates stay dates.');

// Import of staff: every word of the lists is found as it is written in a spreadsheet, also with đ or dj (round 126).
const line = (name) => { const a = app.indexOf(`const ${name} =`); assert(a >= 0, name); return app.slice(a, app.indexOf(';\n', a) + 2); };
const { contractOf, WORDS, wordKey } = new Function(`${line('CYR')}\n${line('fold')}\n${line('CONTRACT_WORDS')}\n${line('PAY_WORDS')}\n${line('wordKey')}\n${line('contractOf')}\nreturn { contractOf, wordKey, WORDS: { ...CONTRACT_WORDS, ...PAY_WORDS } };`)();
for (const w of ['neodređeno', 'neodredjeno', 'Неодређено', 'na neodređeno vreme']) assert.equal(contractOf(w), 'indefinite', w);
for (const w of ['određeno', 'odredjeno', 'Ugovor na određeno']) assert.equal(contractOf(w), 'fixed_term', w);
for (const w of Object.keys(WORDS)) assert.equal(wordKey(w), w, `the list word "${w}" can never be found`);
console.log('import words: found with and without diacritics.');
