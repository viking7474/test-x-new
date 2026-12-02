"use strict";
const assert = require("assert");
const fs = require("fs");
const vm = require("vm");
const source = fs.readFileSync("TLinkIOSTweak/LocaleTimeZoneHooks.x", "utf8");
const baseStart = source.indexOf("static NSString *LTZJavaScriptBaseSource(void)");
assert(baseStart >= 0);
const baseRegion = source.slice(source.indexOf("NSString *base =", baseStart), source.indexOf("return base;", baseStart));
const literals = text => [...text.matchAll(/@?("(?:\\.|[^"\\])*")/g)].map(match => JSON.parse(match[1]));
const base = literals(baseRegion).join("");
const templates = literals(source).filter(text => text.startsWith("// __weaponx_timezone_config__\n") && text.includes("%@"));
assert.strictEqual(templates.length, 1);
const config = value => templates[0].replace("%@", () => JSON.stringify([value]));
function fresh() {
    const context = vm.createContext({});
    const baseline = vm.runInContext("({zone:new Intl.DateTimeFormat().resolvedOptions().timeZone,offset:new Date('2025-01-01T00:00:00Z').getTimezoneOffset()})", context);
    return {context, baseline};
}
function run(code, page) { return vm.runInContext(code, page.context); }
for (const page of [fresh(), fresh()]) {
    run(base, page); run(config("Asia/Tokyo"), page);
    assert.strictEqual(run("new Intl.DateTimeFormat().resolvedOptions().timeZone", page), "Asia/Tokyo");
    assert.strictEqual(run("new Date('2025-01-01T00:00:00Z').getTimezoneOffset()", page), -540);
    const wrapper = run("Date.prototype.getTimezoneOffset", page);
    run(base, page);
    assert.strictEqual(run("Date.prototype.getTimezoneOffset", page), wrapper, "base installation is idempotent");
    assert.strictEqual(run("globalThis.__weaponx_timezone_value__", page), "Asia/Tokyo", "repeat base does not clear latest config");
    run(config(null), page);
    assert.strictEqual(run("new Intl.DateTimeFormat().resolvedOptions().timeZone", page), page.baseline.zone, "null config delegates Intl to native");
    assert.strictEqual(run("new Date('2025-01-01T00:00:00Z').getTimezoneOffset()", page), page.baseline.offset, "null config delegates Date to native");
    run(config("Europe/London"), page);
    assert.strictEqual(run("new Intl.DateTimeFormat().resolvedOptions().timeZone", page), "Europe/London", "reenablement uses latest value");
    assert.strictEqual(run("Number.isNaN(new Date(NaN).getTimezoneOffset())", page), true, "invalid Date preserves native NaN");
}
const parent = fresh(), child = fresh();
run(base, parent); run(config("Asia/Tokyo"), parent);
run(base, child); run(config(null), child);
assert.strictEqual(run("globalThis.__weaponx_timezone_value__", parent), "Asia/Tokyo");
assert.strictEqual(run("globalThis.__weaponx_timezone_value__", child), null, "independent frame-like contexts do not share mutable state");
for (const value of ['quote"slash\\line\n', '\u2028\u2029', '");globalThis.injected=true;//', null]) {
    const page = fresh(); run(base, page); run(config(value), page);
    assert.strictEqual(run("globalThis.__weaponx_timezone_value__", page), value, "JSON packet preserves input value");
    assert.strictEqual(run("globalThis.injected", page), undefined, "encoded value is data, not executable source");
}
// Removing history changes an intervening foreign script's observable state.
// This protects the append-order constraint; it is not a bounded-history claim.
const original = fresh(), pruned = fresh();
for (const page of [original, pruned]) run(base, page);
run(config("Asia/Tokyo"), original);
for (const page of [original, pruned]) {
    run("globalThis.foreignObserved=globalThis.__weaponx_timezone_value__", page);
    run(config("Europe/London"), page);
}
assert.strictEqual(run("globalThis.foreignObserved", original), "Asia/Tokyo");
assert.strictEqual(run("globalThis.foreignObserved", pruned), null);
assert.strictEqual(run("globalThis.__weaponx_timezone_value__", original), run("globalThis.__weaponx_timezone_value__", pruned));
console.log("PASS: Locale timezone v1 scripts, off/reenable, JSON and append-order counterexample (Node VM; native WebKit not implied)");
