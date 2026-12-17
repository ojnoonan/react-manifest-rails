// render: Spreader {"a":"1","b":"2"}
const Leaf = (p) => <div data-a={p.a} data-b={p.b} data-c={p.c} />;
const Spreader = (props) => <Leaf {...props} c="3" />;
