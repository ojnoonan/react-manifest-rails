(function (root, factory) {
  if (typeof define === 'function' && define.amd) { define([], factory); }
  else { root.UmdApp = factory(); }
}(this, function () { return { v: 1 }; }));
