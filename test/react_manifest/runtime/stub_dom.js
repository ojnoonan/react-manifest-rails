// Just enough DOM, React and ReactDOM for lib/react_manifest/runtime/mount.js, evaluated in MiniRacer.
// The "renderer" runs function and class components and honours getDerivedStateFromError, writing each
// portal's output into container.rendered so tests can read what a mount shows.
var window = this;
var errors = [];
window.console = { error: function () { errors.push(Array.prototype.join.call(arguments, " ")); } };

function Node(tag) {
  this.tag = tag; this.attrs = {}; this.children = []; this.parentNode = null; this.listeners = {};
}
Node.prototype.getAttribute = function (n) { return n in this.attrs ? this.attrs[n] : null; };
Node.prototype.setAttribute = function (n, v) { this.attrs[n] = String(v); };
Node.prototype.removeAttribute = function (n) { delete this.attrs[n]; };
Node.prototype.hasAttribute = function (n) { return n in this.attrs; };
Node.prototype.addEventListener = function (n, f) { (this.listeners[n] = this.listeners[n] || []).push(f); };
Node.prototype.appendChild = function (c) { if (c.parentNode) c.parentNode.removeChild(c); c.parentNode = this; this.children.push(c); return c; };
Node.prototype.removeChild = function (c) { this.children.splice(this.children.indexOf(c), 1); c.parentNode = null; return c; };
Node.prototype.replaceChild = function (fresh, old) {
  if (fresh.parentNode) fresh.parentNode.removeChild(fresh);
  var i = this.children.indexOf(old);
  this.children[i] = fresh; fresh.parentNode = this; old.parentNode = null;
  return old;
};
Node.prototype.cloneNode = function (deep) {
  var c = new Node(this.tag);
  for (var k in this.attrs) c.attrs[k] = this.attrs[k];
  c.textContent = this.textContent;
  if (deep) for (var i = 0; i < this.children.length; i++) c.appendChild(this.children[i].cloneNode(true));
  return c;
};
Node.prototype.querySelectorAll = function (selector) {
  var parts = selector.split(",").map(function (s) { return /^([a-z]*)(?:#([\w-]+))?(?:\[([\w-]+)\])?$/.exec(s.trim()); });
  var out = [];
  (function walk(node) {
    for (var i = 0; i < node.children.length; i++) {
      var c = node.children[i];
      if (parts.some(function (p) { return (!p[1] || p[1] === c.tag) && (!p[2] || c.attrs.id === p[2]) && (!p[3] || p[3] in c.attrs); })) out.push(c);
      walk(c);
    }
  })(this);
  return out;
};
Node.prototype.querySelector = function (s) { return this.querySelectorAll(s)[0] || null; };
Node.prototype.fire = function (name, event) { (this.listeners[name] || []).forEach(function (f) { f(event || {}); }); };

function el(tag, attrs, text) {
  var n = new Node(tag);
  for (var k in (attrs || {})) n.attrs[k] = attrs[k];
  n.textContent = text || "";
  return n;
}

var html = new Node("html");
var head = html.appendChild(new Node("head"));
html.appendChild(new Node("body"));
var document = window.document = {
  documentElement: html, head: head, readyState: "complete", listeners: {},
  get body() { return html.children[1]; },
  set body(b) { html.replaceChild(b, html.children[1]); },
  get scripts() { return html.querySelectorAll("script"); },
  addEventListener: function (n, f) { (this.listeners[n] = this.listeners[n] || []).push(f); },
  removeEventListener: function (n, f) { this.listeners[n] = (this.listeners[n] || []).filter(function (g) { return g !== f; }); },
  fire: function (n, e) { (this.listeners[n] || []).forEach(function (f) { f(e || {}); }); },
  createElement: function (t) { return new Node(t); },
  getElementById: function (id) { return html.querySelector("#" + id); },
  querySelectorAll: function (s) { return html.querySelectorAll(s); },
  contains: function (n) { while (n) { if (n === html) return true; n = n.parentNode; } return false; }
};
html.hasAttribute = Node.prototype.hasAttribute;

// --- React ---
function Component(props) { this.props = props; }
var React = window.React = {
  Component: Component, Fragment: "Fragment",
  createElement: function (type, props) {
    var rest = Array.prototype.slice.call(arguments, 2);
    var p = {}; for (var k in (props || {})) p[k] = props[k];
    if (rest.length) p.children = rest.length === 1 ? rest[0] : rest;
    return { $: "el", type: type, props: p, key: props && props.key };
  }
};
var roots = [];
window.ReactDOM = {
  createRoot: function (node) {
    var root = { node: node, trees: [], unmount: function () {}, render: function (tree) { root.trees.push(tree); renderInto(tree); } };
    roots.push(root);
    return root;
  },
  createPortal: function (child, container, key) { return { $: "portal", child: child, container: container, key: key }; }
};

function renderInto(tree) { walk(tree, null); }
function walk(node, container) {
  if (node == null || typeof node === "boolean") return "";
  if (typeof node === "string" || typeof node === "number") return String(node);
  if (Array.isArray(node)) return node.map(function (n) { return walk(n, container); }).join("");
  if (node.$ === "portal") { node.container.rendered = walk(node.child, node.container); return ""; }
  var type = node.type, props = node.props;
  if (typeof type === "string") return walk(props.children, container);
  if (type.prototype && type.prototype.render) {
    var inst = new type(props); inst.state = inst.state || {};
    try { return walk(inst.render(), container); } catch (e) {
      if (!type.getDerivedStateFromError) throw e;
      inst.state = type.getDerivedStateFromError(e);
      if (inst.componentDidCatch) inst.componentDidCatch(e);
      return walk(inst.render(), container);
    }
  }
  return walk(type(props), container);
}
