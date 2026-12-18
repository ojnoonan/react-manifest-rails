// render: UsesStore {}
class Store {
  constructor() { this.items = ["s1", "s2"]; }
}
class SubStore extends Store {
  get first() { return this.items[0]; }
}
const store = new SubStore();
function UsesStore() { return React.createElement("div", null, store.first); }
