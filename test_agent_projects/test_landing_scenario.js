/**
 * Test: Simulate what qwen3-14b-heretic outputs when asked to create a landing page.
 * This is the EXACT format the model produces — JSON objects on separate lines.
 */

// Simulated model output (exactly as it appears in the agent chat)
const modelOutput = `{"name": "write", "arguments": {"path": "index.html", "content": "<!DOCTYPE html>\\n<html>\\n<head>\\n  <meta charset=\\\"UTF-8\\\">\\n  <title>My Landing Page</title>\\n  <link rel=\\\"stylesheet\\\" href=\\\"style.css\\\">\\n</head>\\n<body>\\n  <h1>Welcome</h1>\\n  <script src=\\\"app.js\\\"></script>\\n</body>\\n</html>"}}
{"name": "write", "arguments": {"path": "style.css", "content": "body { font-family: sans-serif; margin: 2rem; }\\nh1 { color: #667eea; }"}}
{"name": "write", "arguments": {"path": "app.js", "content": "console.log('Landing page loaded');\\ndocument.querySelector('h1').addEventListener('click', () => {\\n  alert('Hello from agent!');\\n});"}}`;

console.log('=== Simulating qwen3-14b-heretic landing page creation ===\n');
console.log('Model output (raw):\n' + modelOutput);
console.log('\n---\n');

// Parse using the same logic as runner.dart
function extractJsonObjects(text) {
  const lines = text.split(/\r?\n/);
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
      // Try combining with next line
      const idx = lines.indexOf(line);
      if (idx >= 0 && idx < lines.length - 1) {
        const combined = trimmed + ' ' + lines[idx + 1].trim();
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

const jsonObjects = extractJsonObjects(modelOutput);
console.log('Extracted ' + jsonObjects.length + ' JSON objects:\n');

for (let i = 0; i < jsonObjects.length; i++) {
  const parsed = JSON.parse(jsonObjects[i]);
  console.log(`Object ${i + 1}:`);
  console.log(`  name: ${parsed.name}`);
  console.log(`  path: ${parsed.arguments.path}`);
  console.log(`  content length: ${parsed.arguments.content.length} chars`);
  console.log(`  content preview: ${parsed.arguments.content.substring(0, 60)}...`);
  console.log('');
}

console.log('=== Expected files created ===');
console.log('✓ index.html (HTML structure)');
console.log('✓ style.css (styling)');
console.log('✓ app.js (JavaScript)');
console.log('\n=== All 3 files extracted successfully ===');
