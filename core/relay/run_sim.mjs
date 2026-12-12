/**
 * TE-0 results runner: every density × policy preset × seed, in parallel worker threads.
 *
 *   node core/relay/run_sim.mjs                       # full grid → core/relay/results.json + markdown on stdout
 *   node core/relay/run_sim.mjs --quick               # 10/50 neighbours, 1 seed (about a minute)
 *   node core/relay/run_sim.mjs --densities 10,50 --seeds 1,2,3 --presets baseline,te1 --workers 4
 */

import { writeFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { Worker, isMainThread, parentPort, workerData } from 'node:worker_threads';
import { fileURLToPath } from 'node:url';

import { PRESETS } from './policies.mjs';
import { runSim } from './sim.mjs';

const METRICS = [
  'deliveryRatio',
  'delivered60s',
  'latencyP50',
  'latencyP95',
  'receiptRatio',
  'timeToReceiptP50',
  'bcastCoverage',
  'connectionsPerMsg',
  'dataConnectionsPerMsg',
  'transfersPerMsg',
  'msgTransfersPerMsg',
  'dupTransferShare',
  'failedConnectionShare',
  'evictedOwn',
];

if (!isMainThread) {
  const { neighbours, preset, seed } = workerData;
  const r = runSim({ seed, crowd: { neighbours }, policy: PRESETS[preset] });
  delete r.raw;
  parentPort.postMessage({ neighbours, preset, seed, ...r });
} else {
  const args = process.argv.slice(2);
  const arg = (name, dflt) => {
    const i = args.indexOf(`--${name}`);
    return i >= 0 ? args[i + 1] : dflt;
  };
  const quick = args.includes('--quick');
  const densities = arg('densities', quick ? '10,50' : '10,50,200').split(',').map(Number);
  const seeds = arg('seeds', quick ? '1' : '1,2').split(',').map(Number);
  const presets = arg('presets', Object.keys(PRESETS).join(',')).split(',');
  const out = arg('out', fileURLToPath(new URL('./results.json', import.meta.url)));

  const jobs = [];
  // Biggest crowds first so the long runs start early.
  for (const neighbours of [...densities].sort((a, b) => b - a))
    for (const preset of presets) for (const seed of seeds) jobs.push({ neighbours, preset, seed });

  const results = [];
  const workers = Math.max(1, Math.min(jobs.length, Number(arg('workers', availableParallelism() - 1))));
  let next = 0;
  const started = Date.now();
  await Promise.all(
    Array.from({ length: workers }, async () => {
      while (next < jobs.length) {
        const job = jobs[next++];
        const r = await new Promise((resolve, reject) => {
          const w = new Worker(fileURLToPath(import.meta.url), { workerData: job });
          w.once('message', resolve);
          w.once('error', reject);
        });
        results.push(r);
        process.stderr.write(`done k=${job.neighbours} ${job.preset} seed=${job.seed} (${((Date.now() - started) / 1000).toFixed(0)} s)\n`);
      }
    }),
  );

  // Mean over seeds.
  const rows = [];
  for (const neighbours of densities) {
    for (const preset of presets) {
      const rs = results.filter((r) => r.neighbours === neighbours && r.preset === preset);
      if (!rs.length) continue;
      const row = { neighbours, preset, nodes: rs[0].nodes, seeds: rs.length, msgs: rs.reduce((s, r) => s + r.msgs, 0) };
      for (const k of METRICS) {
        const vals = rs.map((r) => r[k]).filter((v) => v !== null);
        row[k] = vals.length ? vals.reduce((s, v) => s + v, 0) / vals.length : null;
      }
      rows.push(row);
    }
  }
  writeFileSync(out, `${JSON.stringify({ densities, seeds, presets, rows, runs: results }, null, 2)}\n`);

  const f = (v, d = 1) => (v === null ? '—' : v.toFixed(d));
  const pct = (v) => (v === null ? '—' : `${(v * 100).toFixed(1)} %`);
  console.log(
    '| Neighbours | Policy | Delivery (≤ 60 s) | Latency p50 / p95 (s) | RECEIPT back | BCAST coverage | Connections / msg | Transfers / msg | Duplicate transfers | Own frames evicted |',
  );
  console.log('|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|');
  for (const r of rows) {
    console.log(
      `| ${r.neighbours} | ${r.preset} | ${pct(r.deliveryRatio)} (${pct(r.delivered60s)}) | ${f(r.latencyP50)} / ${f(r.latencyP95)} | ${pct(r.receiptRatio)} | ${pct(r.bcastCoverage)} | ${f(r.connectionsPerMsg, 0)} | ${f(r.transfersPerMsg, 0)} | ${pct(r.dupTransferShare)} | ${f(r.evictedOwn, 0)} |`,
    );
  }
}
