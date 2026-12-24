"""Verify local snapshots from agent_write_diagnostic.dart --furniture in Chrome."""
import argparse
import html
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

CHECKS = """
<script>
let notice = '';
window.alert = message => { notice = String(message); };
window.addEventListener('load', () => {
  const q = id => document.getElementById(id);
  const number = id => Number(q(id).textContent.replace(/[^0-9]/g, ''));
  const count = cls => q('rack').querySelectorAll(cls).length;
  function set(id, value) {
    const field = q(id);
    if (typeof value === 'boolean') field.checked = value;
    else field.value = value;
    for (const event of ['input', 'change']) {
      field.dispatchEvent(new Event(event, {bubbles:true}));
    }
  }
  const results = {};
  function check(name, run) {
    try { results[name] = Boolean(run()); }
    catch (err) { results[name] = false; }
  }
  check('controls', () => q('rack') && q('width') && q('height') && q('depth'));
  check('layout', () => getComputedStyle(q('rack')).position === 'relative');
  check('dimensions', () => {
    const before = q('rack').getBoundingClientRect().width;
    set('width', 90);
    const rect = q('rack').getBoundingClientRect();
    return rect.width !== before && number('widthVal') === 90 &&
      rect.height > 0 && rect.height <= 401 &&
      rect.width <= q('rack').parentElement.clientWidth + 1 &&
      Math.abs(rect.width * 2 - rect.height) < 3;
  });
  check('shelves', () => {
    set('shelves', 6);
    return count('.shelf') === 6 && [...q('rack').querySelectorAll('.shelf')].every(
      el => el.getBoundingClientRect().height > 0 && el.getBoundingClientRect().width > 0);
  });
  check('finish', () => {
    const colors = () => [getComputedStyle(q('rack')).borderTopColor,
      getComputedStyle(q('rack').querySelector('.shelf')).backgroundColor];
    const before = colors();
    set('wood', 'walnut');
    return colors().every((value, i) => value !== before[i]);
  });
  check('doors', () => {
    set('doors', true);
    const opened = count('.door') === 2;
    set('doors', false);
    const closed = count('.door') === 0;
    set('doors', true);
    return opened && closed && count('.door') === 2;
  });
  check('price', () => number('price') === Math.round((90*180*.4+35*30+6*500)*1.3)+3000);
  const beforeLoad = document.body.innerText;
  q('load')?.click();
  const notified = notice.length > 0 || beforeLoad !== document.body.innerText;
  if (q('save')) {
    set('height', 160);
    set('depth', 42);
    q('save').click();
  }
  check('reset', () => {
    q('reset').click();
    return q('width').value === '120' && q('height').value === '180' &&
      q('depth').value === '35' && q('wood').value === 'oak' &&
      !q('doors').checked && count('.shelf') === 4 &&
      count('.door') === 0 && number('price') === 11690;
  });
  check('restore', () => {
    q('load').click();
    return notified && q('height').value === '160' && q('depth').value === '42' &&
      q('doors').checked && q('width').value === '90' && q('wood').value === 'walnut' &&
      count('.door') === 2 && count('.shelf') === 6;
  });
  check('fit', () => document.documentElement.scrollWidth <= innerWidth);
  parent.document.title = JSON.stringify({results, errors: window.__tamtootErrors});
});
</script>
"""


def verify(chrome, folder):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for name in ('app.js', 'style.css'):
            if (folder / name).is_file():
                shutil.copyfile(folder / name, root / name)
        page = root / 'index.html'
        prefix = """<!doctype html><meta http-equiv="Content-Security-Policy"
content="default-src 'none'; script-src 'unsafe-inline' file:; style-src 'unsafe-inline' file:; img-src data:; base-uri 'none'; form-action 'none'">
<script>
window.__tamtootErrors = [];
window.addEventListener("error", event => {
  window.__tamtootErrors.push(event.message + " at line " + event.lineno);
});
</script>"""
        page.write_text(prefix + (folder / page.name).read_text(encoding='utf-8') + CHECKS,
                        encoding='utf-8')
        if folder.name == 'step-10':
            wrapper = root / 'mobile.html'
            wrapper.write_text('<title></title><iframe width="360" height="900" srcdoc="' +
                               html.escape(page.read_text(encoding='utf-8')) + '"></iframe>',
                               encoding='utf-8')
            page = wrapper
        dom = subprocess.check_output([
            chrome, '--host-resolver-rules=MAP * ~NOTFOUND', '--headless', '--disable-background-networking',
            '--no-first-run', '--disable-extensions', '--window-size=1100,900',
            '--user-data-dir=' + str(root / 'profile'), '--dump-dom', page.as_uri()
        ], stderr=subprocess.DEVNULL, timeout=20, text=True)
        title = re.search('<title>(.*?)</title>', dom)
        if not title:
            raise ValueError('Missing browser results')
        return json.loads(html.unescape(title[1]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--step', type=int, choices=range(1, 11))
    parser.add_argument('--chrome', default=os.getenv('CHROME') or
                        shutil.which('chromium') or shutil.which('google-chrome') or
                        '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome')
    args = parser.parse_args()
    passed = True
    infrastructure_error = False
    for step in ([args.step] if args.step else range(1, 11)):
        try:
            folder = args.root / f'step-{step}'
            if shutil.which('node') and (folder / 'app.js').exists():
                syntax = subprocess.run(['node', '--check', '-'], input=(folder / 'app.js').read_text(encoding='utf-8'),
                                        capture_output=True, timeout=10, text=True)
                if syntax.returncode:
                    print(f'{step:2}: FAIL JS syntax', ' '.join(syntax.stderr.splitlines()[:5])[:400],
                          'Use backticks for multiline HTML. Insert markup before querying new controls.')
                    passed = False
                    continue
            try:
                report = verify(args.chrome, folder)
            except subprocess.TimeoutExpired:
                # A cold browser launch can stall. Retry the identical snapshot
                # with a fresh profile before requesting any more model edits.
                report = verify(args.chrome, folder)
            if not isinstance(report, dict) or not isinstance(report.get('errors'), list):
                raise ValueError('Missing browser diagnostics')
            results = report.get('results')
            if not isinstance(results, dict) or len(results) != 10:
                raise ValueError('Incomplete browser results')
            failed = [key for key, ok in list(results.items())[:step] if not ok]
            failed.extend(str(error)[:200] for error in dict.fromkeys(report['errors']))
            if not failed:
                print(f'{step:2}: PASS')
                continue
            if 'dimensions' in failed:
                failed.append('Use one scale for width and height, max height 400px, no transform, widthVal=90')
            hints = {
                'shelves': 'insertAdjacentHTML returns undefined. Insert markup on its own line FIRST. Then getElementById shelves and shelvesVal. Listen to input on shelves. Each .shelf needs style.cssText with position:absolute, height:5px, width:100%, background:brown, plus top percentage. Draw immediately too.',
                'finish': 'On wood change set rack.style.borderColor and every .shelf backgroundColor. Apply distinct oak and walnut colors.',
                'doors': 'Bind change directly on #doors with addEventListener. Remove old .door elements, then if checked add two .door children to #rack. Use getComputedStyle(rack).borderTopColor for color, no colors variable in scope.',
                'price': 'Read current DOM inputs on every input and change. For 90,180,35,6,walnut,true use the requested formula.',
                'reset': 'After assigning defaults dispatch bubbling input and change on all controls, including #shelves, #wood, #doors.',
                'restore': 'Before any save, load must show alert when localStorage is empty. No #noData element exists. Save all six parameters. Use checked for doors. Dispatch bubbling input and change events after restoring values.',
                'fit': 'Use border-box, min-width:0, max-width:100% and wrapping for narrow screens.',
            }
            for key, hint in hints.items():
                if key in failed:
                    failed.append(hint)
                    break
            print(f'{step:2}: FAIL', ', '.join(failed))
        except (ValueError, OSError, subprocess.SubprocessError) as exc:
            if isinstance(exc, subprocess.SubprocessError) or not Path(args.chrome).is_file():
                infrastructure_error = True
            print(f'{step:2}: ERROR', exc)
        passed = False
    return 2 if infrastructure_error else (0 if passed else 1)


if __name__ == '__main__':
    raise SystemExit(main())
