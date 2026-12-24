// La nota de pdf-arena con lo medido en esta máquina, a partir de los docs/*.js que escriben sus propios
// `arena.py web` y demás. Si falta alguna medida, o alguna prueba no está bien, termina con error: una
// parte que no se mide no se da por buena.
//   node ci/nota.js DOCS LECTOR [REALES_BIEN/REALES]
const fs = require('fs'), vm = require('vm');
const [docs, id, reales] = process.argv.slice(2);
const w = {}, c = { window: w };
vm.createContext(c);
const males = [];
for (const f of ['datos', 'conformidad', 'estabilidad', 'interactividad', 'corrientes']) {
  try { vm.runInContext(fs.readFileSync(`${docs}/${f}.js`, 'utf8'), c); } catch (e) { males.push(`falta ${f}: ${e.message}`); }
}
const media = a => a.reduce((x, y) => x + y, 0) / a.length;
const notas = {};
function parte(nombre, fn) {
  try {
    const v = fn();
    if (!(v >= 0)) throw new Error('sin medida');
    notas[nombre] = 100 * v;
  } catch (e) { males.push(`${nombre}: ${e.message}`); }
}
const sesiones = () => w.ARENA.pruebas.flatMap(p => p.sesiones.map(s => ({ ...s, pdf: p.id })));
const res = s => w.ARENA.resultados[`${id}:${s.pdf}:${s.id}`] || {};
parte('rendimiento', () => media(sesiones().map(s => {
  const r = res(s);
  if (r.clase !== 'ok') males.push(`${s.pdf} ${s.id}: ${r.clase} (${r.motivo})`);
  return +(r.clase === 'ok');
})));
parte('fidelidad', () => {
  const con = sesiones().filter(s => s.referencia);
  if (con.length < 14) males.push(`solo hay ${con.length} páginas con referencia`);
  return media(con.map(s => {
    const r = res(s);
    console.log(`  dif ${s.pdf} ${s.id}: ${r.dif}`);
    if (r.dif == null) males.push(`${s.pdf} ${s.id}: sin comparar con la referencia`);
    return r.clase === 'ok' && r.dif != null ? Math.max(0, 1 - r.dif / 16) : 0;
  }));
});
parte('estabilidad', () => {
  const E = w.ARENA_ESTABILIDAD, malo = ['cierre', 'cuelgue', 'memoria'];
  return media(E.casos.map(k => {
    const e = (E.resultados[id] || {})[k.id];
    const bien = !!e && !malo.includes(e.estado) && !e.sanitizer;
    if (!bien) males.push(`hostil ${k.id}: ${e ? e.estado : 'sin medir'}`);
    return +bien;
  }));
});
parte('conformidad', () => {
  const C = w.ARENA_CONFORMIDAD;
  return media(C.pruebas.map(p => {
    const r = (C.resultados[id] || {})[p.id] || {};
    if (r.clase !== 'bien') males.push(`conformidad ${p.id}: ${r.clase}`);
    return +(r.clase === 'bien');
  }));
});
parte('interactividad', () => w.ARENA_INTERACTIVIDAD.resultados[id].inter);
parte('corrientes', () => {
  const P = w.ARENA_CORRIENTES, r = P.resultados[id];
  if (r.cuenta.bien !== P.paginas) males.push(`corrientes: ${JSON.stringify(r.cuenta)} de ${P.paginas}`);
  return (r.cuenta.bien || 0) / P.paginas;
});
for (const k in notas) console.log(`${k.padEnd(16)}${notas[k].toFixed(2)}`);
const cinco = ['rendimiento', 'fidelidad', 'estabilidad', 'conformidad', 'interactividad'];
if (reales && [...cinco, 'corrientes'].every(k => k in notas)) {
  const [a, b] = reales.split('/').map(Number);
  console.log(`NOTA ${(media(cinco.map(k => notas[k])) * media([notas.corrientes / 100, a / b])).toFixed(2)} (con ${reales} PDFs reales)`);
}
for (const m of males) console.log('MAL ' + m);
process.exit(males.length ? 1 : 0);
