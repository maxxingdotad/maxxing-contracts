#!/usr/bin/env node
// Fails when a compiled contract is over the EVM runtime limit (EIP-170, 24,576 bytes), which a chain refuses to deploy.
// Usage: node script/check-sizes.mjs [out directory] [source directory]
import {existsSync, readdirSync, readFileSync} from "node:fs";
import {join} from "node:path";

const RUNTIME_BUDGET = 24_576;
const INITCODE_LIMIT = 49_152;
const out = process.argv[2] ?? "out";

if (!existsSync(out)) {
    console.error(`No build output at ${out}. Run forge build first.`);
    process.exit(1);
}

// Only contracts in src/ are deployed. Libraries and test helpers from lib/ are not checked.
const sources = new Set();
(function walk(dir) {
    for (const entry of readdirSync(dir, {withFileTypes: true})) {
        if (entry.isDirectory()) walk(join(dir, entry.name));
        else if (entry.name.endsWith(".sol")) sources.add(entry.name);
    }
})(process.argv[3] ?? "src");

const hexBytes = (object) => (object ? (object.replace(/^0x/, "").length / 2) : 0);
const skipped = (folder) => folder === "build-info" || folder.endsWith(".t.sol") || folder.endsWith(".s.sol");

const contracts = [];
for (const folder of readdirSync(out)) {
    if (skipped(folder) || !sources.has(folder)) continue;
    for (const file of readdirSync(join(out, folder))) {
        if (!file.endsWith(".json")) continue;
        const artifact = JSON.parse(readFileSync(join(out, folder, file), "utf8"));
        const runtime = hexBytes(artifact.deployedBytecode?.object);
        if (runtime === 0) continue;
        contracts.push({name: file.slice(0, -5), runtime, initcode: hexBytes(artifact.bytecode?.object)});
    }
}

const failures = contracts.filter((c) => c.runtime > RUNTIME_BUDGET || c.initcode > INITCODE_LIMIT);
for (const c of contracts.sort((a, b) => b.runtime - a.runtime).slice(0, 10)) {
    console.log(`${c.name.padEnd(36)} runtime ${String(c.runtime).padStart(6)}  initcode ${String(c.initcode).padStart(6)}`);
}

if (failures.length !== 0) {
    console.error(`\nOver budget (runtime ${RUNTIME_BUDGET}, initcode ${INITCODE_LIMIT}): ${failures.map((c) => c.name).join(", ")}`);
    process.exit(1);
}
console.log(`\n${contracts.length} contracts within budget.`);
