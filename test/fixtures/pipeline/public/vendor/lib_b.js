(function (root, factory) {
  if (typeof define === 'function' && define.amd) { define(['liba'], factory); }
  else if (typeof module === 'object' && module.exports) { module.exports = factory(require('liba')); }
  else { root.LibB = factory(root.LibA); }
}(this, function (LibA) { return { b: LibA.name }; }));
