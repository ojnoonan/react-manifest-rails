// JSX -> React.createElement from the acorn-jsx AST the analysis already built, as source edits, so every other byte
// (and every line break) of the file stays where it was and no second parser runs. Mirrors Sucrase's classic
// output (`React.createElement(tag, props, ...children)`, `React.Fragment`, Sucrase's whitespace rules for text).
// Anything it does not model exactly returns null and the caller falls back to Sucrase for the whole file:
// namespaced names, `{...children}`, numeric character references in text, and sources where it cannot place a token.

const IDENT = /^[A-Za-z_$][\w$]*$/;
const newlines = (s) => { let n = 0; for (let i = 0; i < s.length; i++) if (s.charCodeAt(i) === 10) n++; return "\n".repeat(n); };

// Sucrase's formatJSXTextLiteral on the decoded text: a line's leading whitespace and its trailing whitespace before a
// newline go, lines join by one space, tabs and carriage returns inside a line stay as they are.
function cleanText(text) {
  let out = "";
  let ws = "";
  let initial = false;
  let seen = false;
  for (const c of text) {
    if (c === " " || c === "\t" || c === "\r") {
      if (!initial) ws += c;
    } else if (c === "\n") {
      ws = "";
      initial = true;
    } else {
      if (seen && initial) out += " ";
      out += ws + c;
      ws = "";
      seen = true;
      initial = false;
    }
  }
  return initial ? out : out + ws;
}

// Sucrase's formatJSXStringValueLiteral: a newline followed by whitespace becomes one space, a bare newline stays.
function cleanAttr(s) {
  let out = "";
  for (let i = 0; i < s.length; i++) {
    if (s[i] !== "\n") out += s[i];
    else if (i + 1 < s.length && /\s/.test(s[i + 1])) {
      out += " ";
      while (i + 1 < s.length && /\s/.test(s[i + 1])) i++;
    } else out += "\n";
  }
  return out;
}

const tagText = (name, src) => {
  if (name.type === "JSXIdentifier" && name.name.charCodeAt(0) >= 97 && name.name.charCodeAt(0) <= 122) return `'${name.name}'`;
  return null; // expression: the source text stays where it is
};

// edits: [start, end, text, order]; one element or fragment node at a time (children lower themselves).
export function lowerNode(node, src, edits) {
  const add = (start, end, text) => edits.push([start, end, text, edits.length]);
  if (node.type === "JSXFragment") {
    add(node.openingFragment.start, node.openingFragment.end, "React.createElement(React.Fragment, null" + newlines(src.slice(node.openingFragment.start, node.openingFragment.end)));
    add(node.closingFragment.start, node.closingFragment.end, ")" + newlines(src.slice(node.closingFragment.start, node.closingFragment.end)));
  } else {
    const open = node.openingElement;
    const name = open.name;
    if (name.type === "JSXNamespacedName") return false;
    if (name.type === "JSXMemberExpression" && (name.object.type === "JSXNamespacedName" || name.property.type === "JSXNamespacedName")) return false;
    const str = tagText(name, src);
    if (!str && name.type === "JSXIdentifier" && name.name.includes("-")) return false;
    if (str) add(open.start, name.end, "React.createElement(" + str + newlines(src.slice(open.start, name.end)));
    else add(open.start, name.start, "React.createElement(" + newlines(src.slice(open.start, name.start)));
    const attrs = open.attributes;
    if (attrs.length === 0) add(name.end, name.end, ", null");
    else {
      add(name.end, name.end, ", {");
      for (let i = 0; i < attrs.length; i++) {
        const a = attrs[i];
        const last = i === attrs.length - 1;
        if (a.type === "JSXSpreadAttribute") {
          add(a.start, a.start + 1, ""); // {
          add(a.end - 1, a.end, last ? ",}" : ","); // }
        } else {
          if (a.name.type === "JSXNamespacedName") return false;
          const key = a.name.name;
          add(a.name.start, a.name.end, IDENT.test(key) ? key : `'${key}'`);
          if (a.value === null) add(a.name.end, a.name.end, ": true" + (last ? ",}" : ","));
          else {
            add(a.name.end, a.value.start, ":" + newlines(src.slice(a.name.end, a.value.start)) + " ");
            if (a.value.type === "Literal") {
              if (a.value.raw.includes("\n") && a.value.raw.includes("&")) return false; // entity next to a newline: Sucrase decodes in a different order
              add(a.value.start, a.value.end, JSON.stringify(cleanAttr(a.value.value)) + newlines(a.value.raw));
              add(a.value.end, a.value.end, last ? ",}" : ",");
            } else if (a.value.type === "JSXExpressionContainer") {
              add(a.value.start, a.value.start + 1, ""); // {
              add(a.value.end - 1, a.value.end, last ? ",}" : ","); // }
            } else add(a.value.end, a.value.end, last ? ",}" : ","); // an element as the value
          }
        }
      }
    }
    if (open.selfClosing) {
      const slash = src.lastIndexOf("/", open.end - 2);
      if (slash < name.end) return false;
      add(slash, open.end, ")" + newlines(src.slice(slash, open.end)));
    } else {
      add(open.end - 1, open.end, ""); // >
      add(node.closingElement.start, node.closingElement.end, ")" + newlines(src.slice(node.closingElement.start, node.closingElement.end)));
    }
  }
  for (const c of node.children) {
    if (c.type === "JSXText") {
      if (c.raw.includes("&#")) return false;
      const text = cleanText(c.value);
      add(c.start, c.end, (text ? ", " + JSON.stringify(text) : "") + newlines(c.raw));
    } else if (c.type === "JSXExpressionContainer") {
      if (c.expression.type === "JSXEmptyExpression") add(c.start, c.end, newlines(src.slice(c.start, c.end)));
      else {
        add(c.start, c.start + 1, ", ");
        add(c.end - 1, c.end, "");
      }
    } else if (c.type === "JSXSpreadChild") return false;
    else add(c.start, c.start, ", "); // element or fragment child
  }
  return true;
}

// Applies position-ordered edits to src. Zero-width inserts at a position come before a replacement that starts there;
// inserts at one position keep their creation order.
export function applyEdits(src, edits) {
  edits.sort((a, b) => a[0] - b[0] || (a[1] === a[0] ? 0 : 1) - (b[1] === b[0] ? 0 : 1) || a[3] - b[3]);
  let out = "";
  let pos = 0;
  for (const [start, end, text] of edits) {
    if (start < pos) return null; // overlap: not modelled
    out += src.slice(pos, start) + text;
    pos = end;
  }
  return out + src.slice(pos);
}
