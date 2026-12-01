// tests/historique-salaire.test.mjs — helpers purs de la frise « Évolution du salaire » (db/69).
// Données FICTIVES. Lancer : node --test tests/historique-salaire.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import '../agence-calc.js';
const A = globalThis.AgenceCalc;

const L = (o) => ({ annule_le: null, applique_le: '2026-01-01T08:00:00Z', created_at: '2026-01-01T08:00:00Z', cjm_ancien: null, cjm_nouveau: null, ...o });
const rows = [
  L({ id: 'init', salaire_ancien: null, salaire_nouveau: '32000.00', date_effet: '2025-03-03', origine: 'amorcage', created_at: '2026-12-01T10:00:00Z' }),
  L({ id: 'aug', salaire_ancien: '32000.00', salaire_nouveau: '33995.00', date_effet: '2026-01-01', cjm_ancien: 253.02, cjm_nouveau: 268.78 }),
  L({ id: 'fut', salaire_ancien: '33995.00', salaire_nouveau: '35000.00', date_effet: '2027-01-01', applique_le: null }),
  L({ id: 'ann', salaire_ancien: '33995.00', salaire_nouveau: '99999.00', date_effet: '2026-06-01', annule_le: '2026-05-01T00:00:00Z' }),
];

test('variationPct : sens, base nulle ou zéro', () => {
  assert.equal(Math.round(A.variationPct(100, 110) * 10) / 10, 10);
  assert.equal(Math.round(A.variationPct(100, 90) * 10) / 10, -10);
  assert.equal(A.variationPct(null, 10), null);
  assert.equal(A.variationPct(0, 10), null);
});

test('friseSalaire : plus récente en haut, annulée masquée, « à venir » et « actuel » posés', () => {
  const f = A.friseSalaire(rows);
  assert.deepEqual(f.map((l) => l.id), ['fut', 'aug', 'init']);
  assert.equal(f[0].aVenir, true); assert.equal(f[0].actuel, false);
  assert.equal(f[1].actuel, true);
  assert.equal(f[2].actuel, false); assert.equal(f[2].pct, null);   // situation initiale : pas de variation
  assert.equal(Math.round(f[1].pct * 10) / 10, 6.2);
  assert.equal(typeof f[1].salaire_nouveau, 'number');
});

test('friseSalaire : une ligne CJM seul ne prend pas le badge « Actuel », un salaire effacé est typé', () => {
  const f = A.friseSalaire([
    ...rows,
    L({ id: 'cjm', salaire_ancien: '33995.00', salaire_nouveau: '33995.00', date_effet: '2026-11-15', cjm_ancien: 268.78, cjm_nouveau: 300 }),
  ]);
  const cjm = f.find((l) => l.id === 'cjm');
  assert.equal(cjm.type, 'cjm'); assert.equal(cjm.actuel, false);
  assert.ok(cjm.pct > 11 && cjm.pct < 12);
  assert.equal(f.find((l) => l.id === 'aug').actuel, true);
  const e = A.friseSalaire([L({ id: 'x', salaire_ancien: '40000', salaire_nouveau: null, date_effet: '2026-02-01' })]);
  assert.equal(e[0].type, 'efface');
});

test('resumeSalaire : variation totale hors « à venir », null sous 2 points', () => {
  const r = A.resumeSalaire(A.friseSalaire(rows));
  assert.equal(r.depuis, '2025-03-03');
  assert.equal(Math.round(r.pct * 10) / 10, 6.2);
  assert.equal(A.resumeSalaire(A.friseSalaire(rows.slice(0, 1))), null);
  assert.equal(A.resumeSalaire([]), null);
});

test('pointsCourbeSalaire : chronologique, garde le point à venir', () => {
  const p = A.pointsCourbeSalaire(A.friseSalaire(rows));
  assert.deepEqual(p.map((x) => x.date), ['2025-03-03', '2026-01-01', '2027-01-01']);
  assert.equal(p[2].aVenir, true);
});
