// Outline, breadcrumbs, "Go to Symbol" and "Go to Definition" for .pstc files.
// A definition is `: name` or `:: name`; `x constant name` and `variable name` define data;
// `in: vocab` starts a vocabulary; a comment `\ ---- title ----` is a section.
const vscode = require('vscode');

const DEF = /^\s*(::?)\s+(\S+)/;
const DATA = /(?:^|\s)(constant|variable)\s+(\S+)/;
const VOCAB = /^\s*in:\s+(\S+)/;
const SECTION = /^\\\s*-{3,}\s*(.*?)\s*-*\s*$/;

function symbols(doc) {
  const out = [];
  let vocab = null;
  let privateOpen = false;
  for (let i = 0; i < doc.lineCount; i++) {
    const text = doc.lineAt(i).text;
    let m;
    if (/(?:^|\s)<private(?:\s|$)/.test(text)) privateOpen = true;
    if (/(?:^|\s)private>(?:\s|$)/.test(text)) privateOpen = false;
    if ((m = SECTION.exec(text)) && m[1]) {
      out.push({ name: m[1], kind: vscode.SymbolKind.String, line: i, detail: 'section' });
    } else if ((m = VOCAB.exec(text))) {
      vocab = m[1];
      if (vocab !== 'kernel') out.push({ name: vocab, kind: vscode.SymbolKind.Namespace, line: i, detail: 'vocabulary' });
    } else if ((m = DEF.exec(text))) {
      const isPrivate = privateOpen || /(?:^|\s);\s+private\b/.test(text);
      const effect = /\(\s([^)]*)\s\)/.exec(text);
      out.push({
        name: m[2], kind: vscode.SymbolKind.Function, line: i,
        detail: (isPrivate ? 'private ' : '') + (effect ? '( ' + effect[1] + ' )' : ''),
        col: text.indexOf(m[2], text.indexOf(m[1]) + m[1].length),
      });
    } else if ((m = DATA.exec(text))) {
      out.push({
        name: m[2], kind: m[1] === 'variable' ? vscode.SymbolKind.Variable : vscode.SymbolKind.Constant,
        line: i, detail: m[1], col: text.lastIndexOf(m[2]),
      });
    }
  }
  return out;
}

function activate(context) {
  const sel = { language: 'pastiche' };
  context.subscriptions.push(
    vscode.languages.registerDocumentSymbolProvider(sel, {
      provideDocumentSymbols(doc) {
        return symbols(doc).map(s => {
          const range = doc.lineAt(s.line).range;
          const col = s.col === undefined ? 0 : s.col;
          const sel = new vscode.Range(s.line, col, s.line, col + s.name.length);
          return new vscode.DocumentSymbol(s.name, s.detail || '', s.kind, range, sel);
        });
      },
    }),
    vscode.languages.registerDefinitionProvider(sel, {
      async provideDefinition(doc, pos) {
        const range = doc.getWordRangeAtPosition(pos, /\S+/);
        if (!range) return;
        let word = doc.getText(range);
        const colon = word.lastIndexOf(':');
        if (colon > 0 && colon < word.length - 1) word = word.slice(colon + 1); // vocab:word
        const found = [];
        for (const uri of await vscode.workspace.findFiles('**/*.pstc')) {
          const d = await vscode.workspace.openTextDocument(uri);
          for (const s of symbols(d)) {
            if (s.name === word && s.kind !== vscode.SymbolKind.Namespace && s.kind !== vscode.SymbolKind.String) {
              found.push(new vscode.Location(uri, new vscode.Position(s.line, s.col || 0)));
            }
          }
        }
        return found;
      },
    }),
  );
}

module.exports = { activate };
