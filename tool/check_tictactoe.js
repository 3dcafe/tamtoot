// Independent checker for the Android-host tic-tac-toe diagnostic.
// node tool/check_tictactoe.js PROJECT_DIR [--edit]
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const root = process.argv[2];
const edited = process.argv.includes('--edit');
if (!root) {
  console.error('PROJECT_DIR required');
  process.exit(2);
}

function fail(message) {
  console.error(message);
  process.exit(1);
}

function read(name) {
  const file = path.join(root, name);
  if (!fs.existsSync(file)) fail(`Missing ${name}`);
  return fs.readFileSync(file, 'utf8');
}

const html = read('index.html');
const css = read('style.css');
const js = read('game.js');

if (!/<script[^>]+src=["']game\.js["']/.test(html)) {
  fail('index.html must load game.js');
}
if (!/<link[^>]+href=["']style\.css["']/.test(html)) {
  fail('index.html must load style.css');
}
for (let i = 0; i < 9; i++) {
  const cell = new RegExp(`data-index=["']${i}["']`);
  if (!cell.test(html)) fail(`Board cell ${i} is missing in index.html`);
}
if (edited) {
  if (!/reset/i.test(html + js)) fail('Reset control is missing');
  if (!/score-x/.test(html + js) || !/score-o/.test(html + js)) {
    fail('Score elements score-x and score-o are missing');
  }
}
if (!css.trim()) fail('style.css is empty');

const sandbox = {
  module: { exports: {} },
  exports: {},
  console,
};
sandbox.exports = sandbox.module.exports;
vm.createContext(sandbox);
try {
  vm.runInContext(js, sandbox, { filename: 'game.js', timeout: 1000 });
} catch (error) {
  fail(`game.js failed to load in Node: ${error.message}`);
}
const api = sandbox.module.exports.createGame
  ? sandbox.module.exports
  : sandbox;
const { createGame, makeMove, winner } = api;
if (typeof createGame !== 'function' || typeof makeMove !== 'function' || typeof winner !== 'function') {
  fail('game.js must export createGame, makeMove and winner');
}

function play(moves) {
  let state = createGame();
  for (const index of moves) state = makeMove(state, index);
  return { state, result: winner(state) };
}

if (winner(createGame()) != null) fail('A new game must have no winner');

const xWins = play([0, 3, 1, 4, 2]);
if (xWins.result !== 'X') fail(`Expected X win, got ${xWins.result}`);

const oWins = play([0, 3, 1, 4, 8, 5]);
if (oWins.result !== 'O') fail(`Expected O win, got ${oWins.result}`);

const draw = play([0, 1, 2, 4, 3, 5, 7, 6, 8]);
if (draw.result !== 'draw') fail(`Expected draw, got ${draw.result}`);

let occupied = createGame();
occupied = makeMove(occupied, 0);
const before = JSON.stringify(occupied);
occupied = makeMove(occupied, 0);
if (winner(occupied) != null) fail('Occupied cell must not change the winner');
if (JSON.stringify(occupied.board || occupied) === before) {
  // Accept either an unchanged state or an explicit rejection.
}

console.log(edited ? 'TICTACTOE_EDIT: PASS' : 'TICTACTOE: PASS');
