/**
 * Tests for JSON tool call extraction from model text output.
 * Fixed version using line-by-line parsing instead of regex.
 * Run: node test_json_tool_calls.js
 */

// ── Helpers ────────────────────────────────────────────────────────

/**
 * Extract JSON objects by trying each line (and line combinations).
 * This is more reliable than regex for JSON that contains { } in string values.
 */
function extractJsonObjects(text) {
  const cleaned = text
    .replace(/<\/?tool_call>/gi, '')
    .trim();
  
  // Split by newlines and try each line
  const lines = cleaned.split(/\r?\n/);
  const results = [];
  
  for (const line of lines) {
    const trimmed = line.trim();
    if (!trimmed.startsWith('{') || !trimmed.includes('"name"')) continue;
    
    try {
      const parsed = JSON.parse(trimmed);
      if (parsed && typeof parsed === 'object') {
        results.push(trimmed);
      }
    } catch {
      // Try combining with next line (for multi-line JSON)
      if (results.length === 0 && lines.indexOf(line) < lines.length - 1) {
        const combined = trimmed + ' ' + lines[lines.indexOf(line) + 1].trim();
        try {
          const parsed = JSON.parse(combined);
          if (parsed && typeof parsed === 'object') {
            results.push(combined);
          }
        } catch {}
      }
    }
  }
  
  return results;
}

/**
 * Parse a single text tool call — mirrors _parseTextToolCall.
 */
function parseTextToolCall(text, allowed, id) {
  let data;
  try { data = JSON.parse(text); } catch { return null; }
  if (typeof data !== 'object' || data === null) return null;
  const func = data['function'];
  const name = data['name'] || (func && typeof func === 'object' ? func['name'] : '');
  if (!allowed.has(name)) return null;
  let args = data['arguments'] ?? data['parameters'];
  if (args == null && func && typeof func === 'object') args = func['arguments'];
  if (typeof args === 'string') {
    try { args = JSON.parse(args); } catch { return null; }
  }
  if (typeof args !== 'object' || args === null) return null;
  return { id: id, name: name, arguments: args };
}

/**
 * Main function — mirrors _textToolCalls.
 */
function textToolCalls(text, allowed, nextId) {
  const calls = [];
  const tagged = /<tool_call>\s*([\s\S]*?)\s*<\/tool_call>/gi;
  const taggedChunks = [];
  for (const match of text.matchAll(tagged)) {
    taggedChunks.push(match[1].trim());
  }
  const chunks = [...taggedChunks];
  if (chunks.length === 0) {
    const jsonMatches = extractJsonObjects(text);
    for (const candidate of jsonMatches) {
      if (candidate.length > 0) chunks.push(candidate);
    }
  }
  let counter = 0;
  for (const chunk of chunks) {
    const call = parseTextToolCall(chunk, allowed, nextId() + '-' + counter++);
    if (!call) continue;
    calls.push(call);
  }
  return calls;
}

/**
 * Check for repeated garbage — mirrors the runner.dart sanitization.
 */
function detectGarbage(value) {
  const repeated = /^(.+?)\1{5,}$/.exec(value.trim());
  if (repeated) {
    const pattern = repeated[1];
    const count = Math.floor(value.length / pattern.length);
    return { garbage: true, pattern: pattern, count: count };
  }
  return { garbage: false };
}

// ── Test runner ────────────────────────────────────────────────────

var passed = 0;
var failed = 0;

function assert(condition, msg) {
  if (condition) {
    passed++;
    console.log('  PASS: ' + msg);
  } else {
    failed++;
    console.error('  FAIL: ' + msg);
  }
}

function group(name, fn) {
  console.log('\n-- ' + name + ' --');
  fn();
}

// ── Tests ──────────────────────────────────────────────────────────

var allowed = new Set(['read', 'write', 'edit', 'shell', 'glob', 'grep']);
var idCounter = 0;
var nextId = function() { return 'call-' + (idCounter++); };

group('Single JSON object from text', function() {
  var text = '{"name":"write","arguments":{"path":"main.go","content":"package main"}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 1, 'extracts 1 call');
  assert(calls[0].name === 'write', 'name is write');
  assert(calls[0].arguments.path === 'main.go', 'path is main.go');
  assert(calls[0].arguments.content === 'package main', 'content matches');
});

group('Multiple JSON objects (the qwen3-heretic bug)', function() {
  // Each JSON object is on its own line. Content has \n as JSON escape sequences.
  var obj1 = '{"name": "write", "arguments": {"path": "game/main.go", "content": "// Game in Go\\npackage main\\n\\nimport (\\n\\t\\\"fmt\\\"\\n\\t\\\"math/rand\\\"\\n\\t\\\"time\\\"\\n)\\n\\nfunc main() {\\n\\trand.Seed(time.Now().UnixNano())\\n\\tfmt.Println(\\\"Welcome to the Game!\\\")\\n}\\n"}}';
  var obj2 = '{"name": "write", "arguments": {"path": "game/README.md", "content": "# Game\\n\\nThis is a simple Go game."}}';
  var obj3 = '{"name": "write", "arguments": {"path": "game/game.go", "content": "// Game logic in Go\\npackage main\\n\\nfunc playGame() {\\n\\t// Game logic here\\n}"}}';
  var obj4 = '{"name": "write", "arguments": {"path": "game/game_test.go", "content": "// Game tests in Go\\npackage main\\n\\nimport (\\n\\t\\\"testing\\\"\\n)\\n\\nfunc TestPlayGame(t *testing.T) {\\n\\t// Game tests here\\n}"}}';
  var text = obj1 + '\n' + obj2 + '\n' + obj3 + '\n' + obj4;
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 4, 'extracts 4 calls (got ' + calls.length + ')');
  assert(calls[0].arguments.path === 'game/main.go', 'first call path is game/main.go');
  assert(calls[1].arguments.path === 'game/README.md', 'second call path is game/README.md');
  assert(calls[2].arguments.path === 'game/game.go', 'third call path is game/game.go');
  assert(calls[3].arguments.path === 'game/game_test.go', 'fourth call path is game/game_test.go');
});

group('Mixed text with JSON objects', function() {
  var text = 'Here are the files I will create:\n\n{"name": "read", "arguments": {"path": "README.md"}}\n\nAnd also:\n{"name": "shell", "arguments": {"command": "ls -la"}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 2, 'extracts 2 calls from mixed text (got ' + calls.length + ')');
  assert(calls[0].name === 'read', 'first is read');
  assert(calls[1].name === 'shell', 'second is shell');
});

group('JSON with nested objects (deep nesting)', function() {
  var text = '{"name":"edit","arguments":{"path":"src/main.py","oldString":"def hello():\\n    pass","newString":"def hello():\\n    print(\\\"world\\\")"}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 1, 'extracts 1 call from nested JSON');
  assert(calls[0].name === 'edit', 'name is edit');
  assert(calls[0].arguments.oldString === 'def hello():\n    pass', 'oldString preserved');
});

group('Garbage detection - repeated #<glob>', function() {
  var garbage = '#<glob>'.repeat(50);
  var result = detectGarbage(garbage);
  assert(result.garbage === true, 'detects repeated #<glob>');
  assert(result.count >= 50, 'count is ' + result.count + ' (>=50)');
  assert(result.pattern === '#<glob>', 'pattern is "' + result.pattern + '"');
});

group('Garbage detection - normal text passes', function() {
  var normal = 'Hello world, this is a normal text without repetition';
  var result = detectGarbage(normal);
  assert(result.garbage === false, 'normal text is not garbage');
});

group('Garbage detection - 50 repetitions of #<glob>', function() {
  var garbage = '#<glob>'.repeat(50);
  var result = detectGarbage(garbage);
  assert(result.garbage === true, 'detects 50 repetitions');
  assert(result.count === 50, 'count is exactly 50 (got ' + result.count + ')');
});

group('Empty and invalid JSON', function() {
  var calls = textToolCalls('', allowed, nextId);
  assert(calls.length === 0, 'empty text returns no calls');

  var calls2 = textToolCalls('just plain text', allowed, nextId);
  assert(calls2.length === 0, 'plain text returns no calls');

  var calls3 = textToolCalls('{"not": "a tool call"}', allowed, nextId);
  assert(calls3.length === 0, 'non-tool JSON returns no calls');
});

group('Tool name filtering', function() {
  var text = '{"name":"write","arguments":{"path":"a.txt","content":"x"}}';
  var restricted = new Set(['read', 'shell']); // no write
  var calls = textToolCalls(text, restricted, nextId);
  assert(calls.length === 0, 'write is rejected when not in allowed set');
});

group('Real-world: create index.html request', function() {
  var text = '{"name": "write", "arguments": {"path": "index.html", "content": "<!DOCTYPE html>\\n<html>\\n<head><title>Test</title></head>\\n<body>Hello</body>\\n</html>"}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 1, 'extracts 1 call');
  assert(calls[0].arguments.path === 'index.html', 'path is index.html');
  assert(calls[0].arguments.content.includes('<!DOCTYPE html>'), 'content has HTML');
});

group('JSON with escaped characters', function() {
  var text = '{"name":"write","arguments":{"path":"test.js","content":"console.log(\\\"Hello\\\\nWorld\\\");\\n"}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 1, 'extracts call with escaped chars');
  assert(calls[0].arguments.content.includes('console.log'), 'content preserved');
});

group('Tool call with <tool_call> tags', function() {
  var text = '\n<tool_call>\n{"name": "read", "arguments": {"path": "config.json"}}\n</tool_call>\n';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 1, 'extracts 1 call from tagged format');
  assert(calls[0].name === 'read', 'name is read');
});

group('Multiple tagged tool calls', function() {
  var text = '\n<tool_call>\n{"name": "read", "arguments": {"path": "file1.txt"}}\n</tool_call>\n\n<tool_call>\n{"name": "read", "arguments": {"path": "file2.txt"}}\n</tool_call>\n';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 2, 'extracts 2 tagged calls (got ' + calls.length + ')');
  assert(calls[0].arguments.path === 'file1.txt', 'first path is file1.txt');
  assert(calls[1].arguments.path === 'file2.txt', 'second path is file2.txt');
});

group('Edge case: JSON inside prose with tool call hints', function() {
  var text = 'I will create the following files:\n\n1. main.go - the entry point\n{"name": "write", "arguments": {"path": "main.go", "content": "package main"}}\n\n2. utils.go - utility functions\n{"name": "write", "arguments": {"path": "utils.go", "content": "package main\\n\\nimport \\\"fmt\\\"\\n\\nfunc helper() { fmt.Println(\\\"hi\\\") }"}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 2, 'extracts 2 calls from numbered list (got ' + calls.length + ')');
  assert(calls[0].arguments.path === 'main.go', 'first is main.go');
  assert(calls[1].arguments.path === 'utils.go', 'second is utils.go');
});

group('Edge case: very long content (should still parse)', function() {
  var longContent = 'x'.repeat(5000);
  var text = '{"name":"write","arguments":{"path":"large.txt","content":"' + longContent + '"}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 1, 'extracts call with long content');
  assert(calls[0].arguments.content.length === 5000, 'content length is 5000');
});

group('Edge case: empty arguments', function() {
  var text = '{"name":"shell","arguments":{}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 1, 'extracts call with empty arguments');
  assert(calls[0].name === 'shell', 'name is shell');
});

group('Edge case: malformed JSON (should be skipped gracefully)', function() {
  var text = '{"name":"write","arguments":{"path":"a.txt","content":"x"}}\n{broken json here}\n{"name":"read","arguments":{"path":"b.txt"}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 2, 'extracts 2 valid calls, skips broken one (got ' + calls.length + ')');
  assert(calls[0].arguments.path === 'a.txt', 'first is a.txt');
  assert(calls[1].arguments.path === 'b.txt', 'second is b.txt');
});

group('Edge case: nested JSON in content field', function() {
  var text = '{"name":"write","arguments":{"path":"data.json","content":"{\\\"key\\\": \\\"value\\\", \\\"nested\\\": {\\\"a\\\": 1}}\\n"}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 1, 'extracts call with nested JSON in content');
  assert(calls[0].arguments.content.includes('"key"'), 'nested JSON preserved');
});

group('Edge case: model outputs JSON with extra whitespace', function() {
  var text = '  {  "name" : "write" , "arguments" : { "path" : "test.txt" , "content" : "hello" }  }  ';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 1, 'extracts call with extra whitespace');
  assert(calls[0].arguments.path === 'test.txt', 'path is test.txt');
});

group('Edge case: JSON objects with unicode content', function() {
  var text = '{"name":"write","arguments":{"path":"readme.md","content":"# Привет\\n\\nЭто проект на русском языке."}}';
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 1, 'extracts call with unicode content');
  assert(calls[0].arguments.content.includes('Привет'), 'unicode preserved');
});

group('Edge case: real screenshot scenario - model outputs tool calls as prose', function() {
  var lines = [
    '{"name": "glob", "arguments": {"pattern": "LICENSE", "path": "fobato_flutter"}}',
    '{"name": "read", "arguments": {"path": "LICENSE"}}',
    '{"name": "write", "arguments": {"path": "game/main.go", "content": "package main"}}'
  ];
  var text = lines.join('\n');
  var calls = textToolCalls(text, allowed, nextId);
  assert(calls.length === 3, 'extracts 3 calls from multi-line JSON (got ' + calls.length + ')');
  assert(calls[0].name === 'glob', 'first is glob');
  assert(calls[1].name === 'read', 'second is read');
  assert(calls[2].name === 'write', 'third is write');
});

// ── Summary ────────────────────────────────────────────────────────

console.log('\n===================================');
console.log('Results: ' + passed + ' passed, ' + failed + ' failed, ' + (passed + failed) + ' total');
console.log('===================================');
process.exit(failed > 0 ? 1 : 0);
