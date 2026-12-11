const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const filename = path.resolve(__dirname, '../../package/luci-app-airoha-npu/htdocs/luci-static/resources/view/airoha_npu/status.js');
const source = fs.readFileSync(filename, 'utf8');
const format = source.match(/^function fmtFreq\(.*$/m)[0];
const start = source.indexOf('function freqBarState(');
const end = source.indexOf('function renderGovSelect(', start);
assert(start >= 0 && end > start);
const elements = {};
const context = {
    _: value => value,
    E: (tag, attrs, children) => ({ tag, attrs, children }),
    document: { getElementById: id => elements[id] || null }
};
vm.createContext(context);
vm.runInContext(format + '\n' + source.slice(start, end), context);
const text = node => typeof node === 'string' ? node : Array.isArray(node)
    ? node.map(text).join('') : node ? text(node.children) : '';

// Reproduce the XR1710G response: policy absent, but ARMPLL readable at 1200 MHz.
let state = context.freqBarState(0, 0, 0, 1200);
assert.equal(state.oc, false, 'An absent policy must not imply overclocking');
let view = context.renderFreqBar(0, 0, 0, 1200);
assert.equal(text(view), '1200 MHz (PLL; CPUFreq unavailable)');
assert.equal(view.attrs.id, 'airoha-npu-freq-value');
elements['airoha-npu-freq-value'] = { textContent: text(view) };
context.updateFreqBar(0, 0, 0, 1100);
assert.equal(elements['airoha-npu-freq-value'].textContent, '1100 MHz (PLL; CPUFreq unavailable)');

view = context.renderFreqBar(0, 0, 0, 0);
assert.equal(text(view), 'N/A');
assert.equal(view.attrs.id, 'airoha-npu-freq-value', 'Unknown readings must remain pollable');

// Keep normal CPUFreq and known overclock behavior on platforms such as AN7583.
state = context.freqBarState(1000000, 500000, 1200000, 1000);
assert.equal(state.oc, false);
assert.equal(context.freqBarLabel(state, 1000), '1000 MHz');
assert.equal(context.freqBarPct(state, 500000), 71);
state = context.freqBarState(1200000, 500000, 1200000, 1400);
assert.equal(state.oc, true);
assert.equal(context.freqBarLabel(state, 1400), '1400 MHz (OC)');
console.log('CPU view: missing policy, PLL polling, unavailable readings, CPUFreq and overclock regressions passed');
