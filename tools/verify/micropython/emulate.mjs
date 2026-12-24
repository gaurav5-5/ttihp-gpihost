// SPDX-License-Identifier: Apache-2.0
// emulate.mjs: run the MicroPython package of tools/micropython on an emulated RP2040 that is wired to the RTL.
//
//   node emulate.mjs <out-dir> <package-dir> <test.py> [--chip-delay N] [--fault dead|din|noise] [--noise-after CLOCKS] [--uart TEXT] [--gapless]
//
// <out-dir> holds what run_emulated.sh prepared: node_modules, micropython.uf2, bootrom.ts, chip.node.
import fs from 'fs';
import path from 'path';
import { createRequire } from 'module';
import { pathToFileURL } from 'url';

// ---- part 1: arguments and modules
const [outDir, packageDir, testFile, ...options] = process.argv.slice(2);
function option(name, fallback) {
  const i = options.indexOf(name);
  if (i < 0) return fallback;
  return options[i + 1];
}
// system clocks from a chip clock edge to the PIO seeing the new output: 2 for the RP input synchroniser, the rest is
// chip and board delay
const chipDelay = Number(option('--chip-delay', '3'));
const fault = option('--fault', '');
const noiseAfter = Number(option('--noise-after', '450'));

const out = path.resolve(outDir);
const emulator = path.join(out, 'node_modules/rp2040js/dist/esm');
const load = (file) => import(pathToFileURL(path.join(emulator, file)).href);
const { RP2040, RPPIO, StateMachine, USBCDC, ConsoleLogger, LogLevel, GPIOPinState } = await load('index.js');
const { SimulationClock } = await load('clock/simulation-clock.js');
const chip = createRequire(import.meta.url)(path.join(out, 'chip.node'));

// ---- part 2: emulated RP2040
// The emulator runs a PIO block in bursts of its own, at one instruction per cycle whatever the divider, and steps
// disabled state machines too. Its run loop is switched off here; part 4 steps the PIO.
RPPIO.prototype.run = function () {};
// It also ignores the IfEmpty / IfFull bit of PULL / PUSH when autopull / autopush is off. The datasheet makes the bit
// depend on the shift count and threshold only. Below the threshold the instruction does nothing but its side-set.
const executePio = StateMachine.prototype.executeInstruction;
StateMachine.prototype.executeInstruction = function (opcode) {
  if (opcode >>> 13 === 4 && opcode & 0x40) {
    const below = opcode & 0x80 ? this.outputShiftCount < this.pullThreshold : this.inputShiftCount < this.pushThreshold;
    if (below) opcode = 0xa042 | (opcode & 0x1f00);
  }
  executePio.call(this, opcode);
};

const clock = new SimulationClock();
const mcu = new RP2040(clock);
mcu.logger = new ConsoleLogger(LogLevel.Error);
const bootrom = fs.readFileSync(path.join(out, 'bootrom.ts'), 'utf8').match(/0x[0-9a-f]{8}/g);
mcu.loadBootrom(new Uint32Array(bootrom.map(Number)));
const uf2 = fs.readFileSync(path.join(out, 'micropython.uf2'));
for (let at = 0; at + 512 <= uf2.length; at += 512) {
  const address = uf2.readUInt32LE(at + 12);
  const size = uf2.readUInt32LE(at + 16);
  mcu.flash.set(uf2.subarray(at + 32, at + 32 + size), address - 0x10000000);
}
mcu.core.PC = 0x10000000;

// ---- part 3: the chip on its pins
// GPIO numbers of the RP2040 demo board (PINS_RP2040 in gpihost_link.py)
const CLK = 0;
const RST_N = 1;
const UI_IN = [9, 10, 11, 12, 17, 18, 19, 20];
const UO_OUT = [5, 6, 7, 8, 13, 14, 15, 16];
const DIN = 7;

// Levels of all pins as one word. The function and pull of a pin change only when the pad or IO registers are
// written, so the pins are sorted by driver once per such write and not in every cycle.
const PIO1_FUNCTION = 7;
let pinsSorted = false;
let pio1Pins = 0;
let otherPins = [];
for (const peripheral of [mcu.peripherals[0x4001c], mcu.peripherals[0x40014]]) { // PADS_BANK0, IO_BANK0
  const write = peripheral.writeUint32.bind(peripheral);
  peripheral.writeUint32 = (offset, value) => {
    write(offset, value);
    pinsSorted = false;
  };
}
function pinLevels() {
  if (!pinsSorted) {
    pio1Pins = 0;
    otherPins = [];
    for (const gpio of [CLK, RST_N, ...UI_IN]) {
      const plain = !mcu.gpio[gpio].outputOverride && !mcu.gpio[gpio].outputEnableOverride;
      if (mcu.gpio[gpio].functionSelect === PIO1_FUNCTION && plain) pio1Pins |= 1 << gpio;
      else otherPins.push(gpio);
    }
    pinsSorted = true;
    othersStale = true;
  }
  const { gpioValue, gpioOutputEnable } = mcu.sio;
  if (othersStale || gpioValue !== sioValue || gpioOutputEnable !== sioEnable) {
    othersStale = false;
    sioValue = gpioValue;
    sioEnable = gpioOutputEnable;
    othersWord = 0;
    for (const gpio of otherPins) {
      const v = mcu.gpio[gpio].value;
      if (v === GPIOPinState.High || v === GPIOPinState.InputPullUp) othersWord |= 1 << gpio;
    }
  }
  return (mcu.pio[1].pinValues & mcu.pio[1].pinDirections & pio1Pins) | othersWord;
}
let othersStale = true;
let sioValue = 0; // the pins that the state machine does not drive are plain GPIO, moved by the CPU
let sioEnable = 0;
let othersWord = 0;
let lastLevels = 0;

// The same for the inputs that the state machines read: a pin input also sees what the RP drives
const UO_MASK = UO_OUT.reduce((mask, gpio) => mask | (1 << gpio), 0);
let inputWord = 0;
Object.defineProperty(mcu, 'gpioValues', { get: () => (inputWord | (lastLevels & ~UO_MASK)) >>> 0 });
const stats = { clocks: 0, uneven: 0, lateData: 0, runs: 0 };
let lastClk = 0;
let lastRst = 0;
let lastUi = 0;
let uoNow = 0;
let outputs = []; // [cycle, uo_out] on their way to the RP
let dinHistory = 0;
const wire = []; // uo_out[0] in every chip clock

function driveChip(clk, rst, ui) {
  let uiSeen = ui;
  if (fault === 'din') { // HOST_DIN three chip clocks late: outside the window of the link at 4 clocks per bit
    uiSeen = (ui & ~(1 << DIN)) | (((dinHistory >> 3) & 1) << DIN);
  }
  let pins = chip.step(clk, rst, uiSeen, 0);
  if (fault === 'dead') pins = 0;
  if (fault === 'noise') pins ^= noise(clk, pins);
  const uo = pins & 0xff;
  if (uo !== uoNow) {
    uoNow = uo;
    outputs.push([cycle + chipDelay, uo]);
  }
}

// Noise on HOST_DOUT, only at the full chip clock (2 system cycles): 8 clocks, some clocks after every 7th HOST_IRQ.
// 450: in the receive loop, the answer with the received word, or a time without an answer.
// 130: in the transmit loop, the FIFO flags after a push, or a time without an answer.
let irqs = 0;
let irqBefore = 0;
let sinceIrq = 0;
function noise(clk, pins) {
  const irq = (pins >> 7) & 1;
  if (period !== 2) irqs = 0;
  if (irq && !irqBefore) {
    irqs++;
    sinceIrq = 0;
  }
  irqBefore = irq;
  if (clk) sinceIrq++;
  if (irqs === 0 || irqs % 7 || sinceIrq < noiseAfter || sinceIrq >= noiseAfter + 8) return 0;
  return 0x40;
}

function chipTick() {
  while (outputs.length && outputs[0][0] <= cycle) {
    const uo = outputs.shift()[1];
    for (let i = 0; i < 8; i++) {
      const value = ((uo >> i) & 1) === 1;
      if (mcu.gpio[UO_OUT[i]].rawInputValue !== value) mcu.gpio[UO_OUT[i]].setInputValue(value);
      if (value) inputWord |= 1 << UO_OUT[i];
      else inputWord &= ~(1 << UO_OUT[i]);
    }
  }
  const levels = pinLevels();
  if (levels === lastLevels) return;
  lastLevels = levels;
  const clk = (levels >> CLK) & 1;
  const rst = (levels >> RST_N) & 1;
  let ui = 0;
  for (let i = 0; i < 8; i++) ui |= ((levels >> UI_IN[i]) & 1) << i;
  if (rst !== lastRst || ui !== lastUi) {
    // data that moves together with the rising clock edge has no setup time on real silicon
    if (clk && !lastClk && (ui ^ lastUi) & 0xc0) stats.lateData++;
    lastRst = rst;
    lastUi = ui;
    driveChip(lastClk, rst, ui);
  }
  if (clk !== lastClk) {
    lastClk = clk;
    if (clk) {
      dinHistory = (dinHistory << 1) | ((ui >> DIN) & 1);
      stats.clocks++;
      checkPeriod();
    }
    driveChip(clk, rst, ui);
    if (clk) wire.push(uoNow & 1);
  }
}

// Every chip clock period must have the same length while the state machine runs.
let lastRise = -1;
let period = 0;
function checkPeriod() {
  if (lastRise >= 0) {
    const now = cycle - lastRise;
    if (period && now !== period) stats.uneven++;
    period = now;
  }
  lastRise = cycle;
}
function clockStarted() {
  lastRise = -1;
  period = 0;
  stats.runs++;
}

// ---- part 4: one clock for CPU, PIO, DMA and chip
let cycle = 0;
const LINK_SM = mcu.pio[1].machines[0];
const phase = new Map();
let linkWasOn = false;

// The running state machines per PIO block. They change only when a CTRL register (offset 0) is written.
let running = [];
let pioWritten = false;
for (const pio of mcu.pio) {
  const write = pio.writeUint32.bind(pio);
  pio.writeUint32 = (offset, value) => {
    write(offset, value);
    pioWritten = true;
    if (offset !== 0) return;
    running = [];
    for (const block of mcu.pio) {
      const machines = block.machines.filter((sm) => sm.enabled);
      for (const sm of block.machines) {
        if (sm.enabled) continue;
        phase.delete(sm);
        delays.delete(sm);
      }
      if (machines.length) running.push([block, machines]);
    }
  };
}

// One cycle of a state machine. The emulator only counts the delay cycles of an instruction ("[n]"); here they pass.
const delays = new Map();
function stepMachine(sm) {
  const delay = delays.get(sm) ?? 0;
  if (delay > 0) {
    delays.set(sm, delay - 1);
    return;
  }
  const before = sm.cycles;
  if (sm.waiting) {
    sm.checkWait(); // the cycle in which a stall ends is the one that executes the instruction
    if (!sm.waiting) delays.set(sm, sm.cycles - before);
  } else {
    sm.step();
    delays.set(sm, sm.cycles - before - 1);
  }
}

function pioTick() {
  for (const [pio, machines] of running) {
    for (const sm of machines) {
      // divider as 16.8 fixed point
      let left = (phase.get(sm) ?? 0) - 256;
      if (left < 0) {
        stepMachine(sm);
        left += (sm.clockDivInt || 65536) * 256 + sm.clockDivFrac;
      }
      phase.set(sm, left);
    }
    pio.checkChangedPins();
  }
}

function tick() {
  cycle++;
  const linkOn = LINK_SM.enabled;
  if (linkOn && !linkWasOn) clockStarted();
  linkWasOn = linkOn;
  pioTick();
  chipTick();
  clock.tick(1e9 / mcu.clkSys);
}

// While no state machine runs, the chip clock stands still and time is kept in steps of up to 200 cycles.
let idleCycles = 0;
function passIdleTime() {
  if (idleCycles) clock.tick((idleCycles * 1e9) / mcu.clkSys);
  idleCycles = 0;
}

function run(cycles) {
  const end = cycle + cycles;
  while (cycle < end) {
    if (mcu.core.waiting) {
      if (running.length) {
        tick();
      } else {
        passIdleTime();
        const nanos = clock.nanosToNextAlarm;
        clock.tick(nanos);
        cycle += Math.max(1, Math.round((nanos * mcu.clkSys) / 1e9));
      }
      continue;
    }
    const used = mcu.core.executeInstruction();
    if (running.length) {
      passIdleTime();
      for (let i = 0; i < used; i++) tick();
    } else {
      cycle += used;
      idleCycles += used;
      linkWasOn = false;
      if (pioWritten) {
        pioWritten = false;
        for (const pio of mcu.pio) pio.checkChangedPins();
      }
      chipTick();
      if (idleCycles >= 200) passIdleTime();
    }
  }
  passIdleTime();
}

// ---- part 5: files and test over the serial REPL
const cdc = new USBCDC(mcu.usbCtrl);
let serial = '';
let echo = false;
cdc.onSerialData = (bytes) => {
  const text = Buffer.from(bytes).toString('latin1');
  serial += text;
  if (echo) process.stdout.write(text.replace(/[\x04\r]/g, ''));
};
const type = (text) => {
  for (const b of Buffer.from(text, 'latin1')) cdc.sendSerialByte(b);
};
function waitFor(text, seconds) {
  const end = clock.nanos + seconds * 1e9;
  while (!serial.includes(text)) {
    if (clock.nanos > end) {
      console.log(`FAIL no "${text}" within ${seconds} s of board time; last output: ${JSON.stringify(serial.slice(-300))}`);
      process.exit(1);
    }
    run(5000);
  }
  const at = serial.indexOf(text) + text.length;
  const before = serial.slice(0, at);
  serial = serial.slice(at);
  return before;
}
function execute(code, seconds = 5) {
  for (let i = 0; i < code.length; i += 256) {
    type(code.slice(i, i + 256));
    while (!cdc.txFIFO.empty) run(2000);
  }
  type('\x04');
  waitFor('OK', 5);
  const answer = waitFor('\x04>', seconds);
  const [stdout, stderr] = answer.split('\x04');
  if (stderr) {
    console.log('FAIL exception on the board:\n' + stderr);
    process.exit(1);
  }
  return stdout;
}

let connected = false;
cdc.onDeviceConnected = () => {
  connected = true;
};
while (!connected) run(100000);
type('\r\n');
waitFor('>>> ', 10);
type('\x01'); // raw REPL, the mode Thonny and mpremote use
waitFor('raw REPL; CTRL-B to exit\r\n>', 5);
console.log(execute('import os; print(os.uname().version, os.uname().machine, end="")'));

// The emulator cannot erase flash, so the files go to a RAM disk.
execute(`import os
class RAMDisk:
    def __init__(self, blocks):
        self.data = bytearray(blocks * 512)
    def readblocks(self, n, buf, off=0):
        buf[:] = memoryview(self.data)[n * 512 + off:n * 512 + off + len(buf)]
    def writeblocks(self, n, buf, off=0):
        self.data[n * 512 + off:n * 512 + off + len(buf)] = buf
    def ioctl(self, op, arg):
        if op == 4:
            return len(self.data) // 512
        if op == 5:
            return 512
        return 0
disk = RAMDisk(120)
os.VfsLfs2.mkfs(disk)
os.mount(disk, '/')
os.chdir('/')
`);
const files = fs.readdirSync(packageDir, { recursive: true, withFileTypes: true });
const boardDir = '/examples/' + path.basename(path.resolve(packageDir));
execute(`import os\nfor d in ('/examples', '${boardDir}', '${boardDir}/programs'):\n    os.mkdir(d)\n`);
for (const entry of files) {
  if (!entry.isFile() || entry.parentPath.includes('__pycache__')) continue;
  const file = path.join(entry.parentPath, entry.name);
  // the content goes straight into a buffer in the board's memory, which saves the serial transfer
  const data = fs.readFileSync(file);
  const address = Number(execute(`import uctypes\nbuf = bytearray(${data.length})\nprint(uctypes.addressof(buf))`));
  mcu.sram.set(data, address - 0x20000000);
  execute(`with open('${boardDir}/${path.relative(packageDir, file)}', 'wb') as f:\n    f.write(buf)\ndel buf`);
}

echo = true;
const common = fs.readFileSync(path.join(path.dirname(testFile), 'common.py'), 'utf8');
const printed = execute(`${common}\n${fs.readFileSync(testFile, 'utf8')}\nfinish()\n`, 60);
echo = false;

let failed = !printed.includes('DEVICE RESULT: PASS');
function check(ok, text) {
  console.log((ok ? 'PASS ' : 'FAIL ') + text);
  if (!ok) failed = true;
}
check(stats.uneven === 0, `chip clock: ${stats.clocks} clocks in ${stats.runs} runs, ${stats.uneven} uneven periods`);
check(stats.lateData === 0, `host pins never change on the rising chip clock edge (${stats.lateData} times)`);

// The UART bytes read straight from the chip's pin, 434 clocks per bit, without any code of the board.
function uartBytes(line, bit) {
  const bytes = [];
  const starts = [];
  let i = 0;
  while (i + 10 * bit <= line.length) {
    if (line[i] === 1 && line[i + 1] === 0) {
      const mid = (k) => line[i + 1 + k * bit + (bit >> 1)];
      let value = 0;
      for (let k = 0; k < 8; k++) value |= mid(1 + k) << k;
      if (mid(0) === 0 && mid(9) === 1) {
        bytes.push(value);
        starts.push(i);
        i += 9 * bit + (bit >> 1);
        continue;
      }
    }
    i++;
  }
  return { bytes, starts };
}
const wanted = option('--uart', '');
if (wanted) {
  const { bytes, starts } = uartBytes(wire, 434);
  const text = Buffer.from(bytes).toString('latin1');
  check(text === wanted, `UART bytes on uo_out[0]: ${JSON.stringify(text.slice(0, 40))}`);
  if (options.includes('--gapless')) {
    const spaces = starts.slice(1).map((at, k) => at - starts[k]);
    const [least, most] = [Math.min(...spaces), Math.max(...spaces)];
    check(most - least < 14, `no pause: ${least} to ${most} clocks from byte to byte`); // 14 clocks are one time slice
  }
}
console.log(failed ? 'RESULT: FAIL' : 'RESULT: PASS');
process.exit(failed ? 1 : 0);
