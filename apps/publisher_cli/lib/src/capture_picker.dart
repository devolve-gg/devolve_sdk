import 'dart:convert';

/// A local file with no network access or connection to the publisher session.
String capturePicker(int count, String publishCommand, String captureId) =>
    '''
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src 'self' file:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>Review screenshots · Devolve</title>
<style>
*{box-sizing:border-box}
body{margin:0;background:#141418;color:#f5f4f1;font:16px/1.5 system-ui,sans-serif;--lime:#d9ff59;--dim:#bab9c4;--line:#39383e}
main{margin:auto;max-width:1200px;padding:4vh 4vw 5vh}
header,.row{display:flex;align-items:center;justify-content:space-between;gap:14px;flex-wrap:wrap}
header{font:600 12px/1.5 monospace;letter-spacing:.09em;text-transform:uppercase;color:var(--dim);padding:18px 0;border-bottom:1px solid var(--line)}
header b{color:var(--lime)}
h1{font-size:clamp(32px,4.4vw,54px);letter-spacing:-.045em;line-height:1.1;margin:36px 0 12px}
p{color:var(--dim);max-width:76ch}
button{font:inherit;color:inherit;background:none;cursor:pointer;border:0;padding:0}
button:focus-visible{outline:3px solid #58e1da;outline-offset:-3px}
section{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,300px),1fr));gap:14px;margin:28px 0}
article{background:#1e1e24;border:2px solid var(--line);border-radius:10px;overflow:hidden}
article.active{border-color:var(--lime)}
img,.zoom{display:block;width:100%;height:auto}
.zoom{position:relative}
.zoom span{position:absolute;bottom:6%;right:4%;color:white;font-size:19px}
.pick{width:100%;display:flex;align-items:center;justify-content:space-between;gap:8px;padding:12px 14px;border-top:1px solid var(--line)}
.pick span{display:grid;place-items:center;width:28px;aspect-ratio:1;border:1px solid #aaa9b1;border-radius:50%;font:600 14px monospace}
.active .pick span{color:#141418;background:var(--lime);border-color:var(--lime)}
code{color:var(--lime);display:block;padding:18px 20px;background:#0d0d10;border-left:3px solid var(--lime);overflow-wrap:anywhere;font:15px/1.5 monospace;margin:12px 0;user-select:all}
.row button{color:var(--lime);text-decoration:underline;text-underline-offset:4px}
dialog{background:#1e1e24;color:white;padding:12px;border:1px solid var(--line);border-radius:12px;width:min(95vw,1280px)}
dialog::backdrop{background:#000d}
dialog img{max-height:78vh;object-fit:contain}
dialog .row{padding:8px}
</style>
<main>
<header><b>Devolve / Publisher CLI</b><span>Local review · 7 days</span></header>
<h1>Choose your screenshots</h1>
<p>Click an image to inspect it. Select captions in gallery order. Check for private information before publishing. Without an icon, the first shot becomes your hub thumbnail.</p>
<section aria-label="Screenshots">
${[for (var i = 1; i <= count; i++) '''
<article>
<button class="zoom"><img src="$i.jpg" alt="Enlarge screenshot $i"><span aria-hidden="true">↗</span></button>
<button class="pick" aria-pressed="false">Screenshot $i<span>+</span></button>
</article>'''].join()}
</section>
<div class="row"><strong id="count" aria-live="polite"></strong><button id="reset">Clear selection</button></div>
<p>Run this command in your terminal to publish. Only selected images will be uploaded.</p>
<code id="command">${htmlEscape.convert(publishCommand)}</code>
<div class="row"><button id="copy">Copy command</button><span id="status" role="status"></span></div>
</main>
<dialog><img alt=""><div class="row"><strong></strong><button>Close</button></div></dialog>
<script>
const selected = [];
const dialog = document.querySelector('dialog');
const command = document.querySelector('#command');
const prefix = command.textContent;
const statusLabel = document.querySelector('#status');
const cards = document.querySelectorAll('article');
function render() {
  cards.forEach((card, i) => {
    const order = selected.indexOf(i+1)+1;
    card.classList.toggle('active', order>0);
    card.querySelector('.pick').setAttribute('aria-pressed', String(order>0));
    card.querySelector('.pick span').textContent = order || '+';
  });
  document.querySelector('#count').textContent = selected.length
    ? 'Gallery order  ' + selected.join(' → ') : 'No screenshots selected';
  command.textContent = prefix + (selected.length ? ' --capture-id $captureId --screenshots '+selected.join(',') : '') + ' --yes';
  statusLabel.textContent = '';
}
cards.forEach((card, i) => {
  card.querySelector('.zoom').onclick = () => {
    dialog.querySelector('img').src = card.querySelector('img').src;
    dialog.querySelector('strong').textContent = 'Screenshot '+(i+1);
    dialog.showModal();
  };
  card.querySelector('.pick').onclick = () => {
    const index = selected.indexOf(i+1);
    if (index<0) selected.push(i+1);
    else selected.splice(index,1);
    render();
  };
});
dialog.querySelector('button').onclick = () => dialog.close();
document.querySelector('#reset').onclick = () => { selected.length = 0; render(); };
document.querySelector('#copy').onclick = async () => {
  try {
    await navigator.clipboard.writeText(command.textContent);
    statusLabel.textContent = 'Command copied';
  } catch {
    window.getSelection().selectAllChildren(command);
    statusLabel.textContent = 'Press Ctrl+C or ⌘C to copy';
  }
};
render();
</script>
</html>
''';
